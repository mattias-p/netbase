package My::Tcp;
use v5.26;
use warnings;

use Carp qw( croak );
use IO::Async::Stream;
use IO::Async::Timer::Countdown;
use My::Util qw( get_task_id log_exchange );
use Readonly;
use Zonemaster::LDNS::Packet;

Readonly my $QUERY_ID_UBOUND => 65536;

=head1 NAME

My::Tcp - A class for async TCP connections.

=head1 DESCRIPTION

=head2 Instance lifecycle

Upon construction, a L<My::Tcp> instance immediately starts connecting to its server. The
constructor does not wait for the connection to complete before returning.

A deadline is also set for the establishment of the connection. If the deadline is reached
before the connection is established, that is considered an error.

A L<My::Tcp> instance starts accepting requests immediately upon construction. An instance
stops accepting requests if an error occurs, or when it has accepted a maximum number of
requests. Once it has stopped accepting requests, it will never accept a request again.

=head2 Task lifecycle

A task is created when a L<My::Tcp> instance accepts (returns a task id for) a request (a
method call) to send a query (a DNS message).

Once a request is accepted, and the L<My::Tcp> instance has established its connection,
the query is sent immediately.

Once the query is sent, a deadline is set for the arrival of the response. If the deadline
is reached before the response, that is considered an error.

A task is terminated when a response is received for it, or when an error occurs that
affects it.

=head2 Events

Every event is associated with a task. The event signals the termination of the task.

An event is either a response event or an error event.

=head2 Errors

This module employs the following error handling strategies.

=over 4

=item Query-level strategy

This strategy is applicable for write I/O errors and response timeouts.

Steps:

=over 4

=item Terminate the relevant task with an event representing the error.

=item Mark the L<My::Tcp> instance as not accepting requests.

=back

=item Connection-level strategy

This strategy is applicable for connection errors, timeout errors, read errors, and at end
of file.

Steps:

=over 4

=item Terminate each outstanding tasks with an event representing the error.

=item Mark the L<My::Tcp> instance as not accepting requests.

=item Mark the L<My::Tcp> instance as unhealthy.

=back

=back

=head1 GLOBAL VARIABLES

=head2 $DNS_PORT

The port number DNS servers listen on.

=cut

our $DNS_PORT = 53;

=head2 $CONNECT_TIMEOUT_SECONDS

The maximum time allowed to establish the connection to the server.

=cut

our $CONNECT_TIMEOUT_SECONDS = 15;

=head2 $RESPONSE_TIMEOUT_SECONDS

The maximum time allowed between sending of a request and the reception of its response.

=cut

our $RESPONSE_TIMEOUT_SECONDS = 15;

=head2 $MAX_TASKS

Maximum number of requests to be accepted over the lifetime of a single instance.

Must be strictly less than $QUERY_ID_UBOUND.

=cut

our $MAX_TASKS = 32768;    # Must be strictly smaller than $QUERY_ID_UBOUND

=head1 CONSTRUCTORS

=head2 new( $dispatcher, $dest, $socket_id )

Constructs a new instance and starts connecting to a server.

Arguments:

=over 4

=item C<$dispatcher> - a L<My::Dispatcher>. Drives the processing.

=item C<$dest> - a L<My::Destination>. The server to connect to.

=item C<$socket_id> - an unsigned integer. The socket id to tag all issued task ids with.

=back

=cut

sub new {
    my ( $class, $dispatcher, $dest, $socket_id ) = @_;

    my $self = {
        is_accepting  => 1,
        is_connected  => 0,
        is_healthy    => 1,
        pending       => [],
        queries       => {},
        timers        => {},
        connect_timer => undef,
        stream        => undef,
        dest_id       => $dest->string,
        socket_id     => $socket_id,
        dispatcher    => $dispatcher,
    };

    bless $self, $class;

    $self->{connect_timer} = $self->_start_timer(
        $CONNECT_TIMEOUT_SECONDS,
        sub {
            $self->_invalidate_stream( 'expire', 'TIMEOUT' );
        }
    );

    $dispatcher->{loop}->connect(
        addr => {
            family   => 'inet',
            socktype => 'stream',
            port     => $DNS_PORT,
            ip       => $dest->addr,
        },

        on_connect_error => sub {
            my $syscall = shift;
            my $errno   = pop;

            $self->_invalidate_stream( $syscall, $errno );
        },

        on_connected => sub {
            my ( $handle ) = @_;

            if ( !$self->{is_healthy} ) {
                close $handle;

                return;
            }

            $self->_cancel_timer( $self->{connect_timer} );
            $self->{connect_timer} = undef;
            $self->{is_connected}  = 1;

            $self->{stream} = IO::Async::Stream->new(
                handle => $handle,

                on_read_error => sub {
                    my ( $stream, $errno ) = @_;

                    $self->_invalidate_stream( 'read', $errno );
                },

                on_read_eof => sub {
                    $self->_invalidate_stream( 'read', 'EOF' );
                },

                on_read => sub {
                    my ( $stream, $bufref, $eof ) = @_;

                    my $wire = $self->_read_wire( $bufref );
                    if ( !defined $wire ) {
                        return 0;
                    }
                    if ( length $wire < 12 ) {
                        return 1;
                    }

                    my $reply = eval { Zonemaster::LDNS::Packet->new_from_wireformat( $wire ); };
                    if ( !$reply ) {
                        return 1;
                    }

                    my $query = $self->{queries}{ $reply->id };
                    if (   !defined $query
                        || !$query->matches_question( $reply ) )
                    {
                        return 1;
                    }

                    $self->_cancel_timer( delete $self->{timers}{ $reply->id } );
                    $self->_emit_event( $reply->id, $reply );

                    return 1;
                },
            );

            $dispatcher->add_notifier( $self->{stream} );

            while ( my $entry = shift @{ $self->{pending} } ) {
                my ( $query_id, $query ) = @{$entry};

                $self->_send_query( $query_id, $query );
            }
        },
    );

    return $self;
}

=head2 $obj->request( $query )

Request a DNS exchange.

Arguments:

=over 4

=item $query - a L<My::Query>. The query to send.

=back

Returns a task id for the DNS exchange, or C<undef> if the instance is not accepting
requests.

=cut

sub request {
    my ( $self, $query ) = @_;

    if ( !$self->{is_accepting} ) {
        return undef;
    }

    my $query_id = $self->_new_query_id;

    if ( $self->{is_connected} ) {
        $self->_send_query( $query_id, $query );
    }
    else {
        push @{ $self->{pending} }, [ $query_id, $query ];
    }

    $self->{queries}{$query_id} = $query;
    if ( scalar keys %{ $self->{queries} } >= $MAX_TASKS ) {
        $self->{is_accepting} = 0;
    }

    return $self->_get_task_id( $query_id );
}

=head2 is_healthy

Check whether the instance is healthy.

An unhealthy instance will never emit an event again.

=cut

sub is_healthy {
    my ( $self ) = @_;

    $self->{is_healthy};
}

=head2 is_waiting

Check whether the instance is waiting.

An instance is waiting when it has one or more outstanding tasks for which the query has
been sent.

=cut

sub is_waiting {
    my ( $self ) = @_;

    return %{ $self->{timers} } > 0;
}

=head2 dest_id

Get a string representation of the server address.

=cut

sub dest_id {
    my ( $self ) = @_;

    return $self->{dest_id};
}

=head2 socket

Return the underlying L<IO::Async::Stream>, or C<undef> if the connection is not open.

=cut

sub socket {
    my ( $self ) = @_;

    return $self->{stream};
}

=head2 close_socket

Closes the underlying socket.

Dies if called while there are outstanding tasks.

=cut

sub close_socket {
    my ( $self ) = @_;

    if ( %{ $self->{timers} } || @{ $self->{pending} } ) {
        croak "close_socket must not be called while there are outstanding tasks";
    }

    if ( defined $self->{stream} ) {
        $self->{dispatcher}->remove_notifier( $self->{stream} );
        $self->{stream}->close_now;
        $self->{stream} = undef;
    }

    return;
}

sub _new_query_id {
    my ( $self ) = @_;

    my $start = int rand $QUERY_ID_UBOUND;

    for ( my $query_id = $start ; $query_id < $QUERY_ID_UBOUND ; $query_id++ ) {
        return $query_id
          if !exists $self->{queries}{$query_id};
    }

    for ( my $query_id = 0 ; $query_id < $start ; $query_id++ ) {
        return $query_id
          if !exists $self->{queries}{$query_id};
    }

    croak 'invariant violation: $MAX_TASKS < $QUERY_ID_UBOUND';
}

sub _emit_event {
    my ( $self, $query_id, $event ) = @_;

    # Mark as reported, and protect against reuse
    $self->{queries}{$query_id} = undef;

    $self->{dispatcher}->add_result( $self->_get_task_id( $query_id ), $event );

    return;
}

sub _send_query {
    my ( $self, $query_id, $query ) = @_;

    my $wire  = $query->to_wire( $query_id );
    my $frame = pack( 'n', length $wire ) . $wire;

    $self->{timers}{$query_id} = $self->_start_timer(
        $RESPONSE_TIMEOUT_SECONDS,
        sub {
            $self->_cancel_timer( delete $self->{timers}{$query_id} );
            $self->_emit_event( $query_id, [ 'expire', 'TIMEOUT' ] );
            $self->_retire_stream;
        }
    );

    $self->{stream}->write(
        $frame,

        on_error => sub {
            my ( $stream, $errno ) = @_;

            $self->_cancel_timer( delete $self->{timers}{$query_id} );
            $self->_emit_event( $query_id, [ 'write', $errno ] );
            $self->_retire_stream;
        },
    );

    log_exchange $self->_get_task_id( $query_id ), "sent";

    return;
}

sub _get_task_id {
    my ( $self, $query_id ) = @_;

    return get_task_id( $self->{socket_id}, $query_id );
}

sub _start_timer {
    my ( $self, $delay, $on_expire ) = @_;

    my $timer = IO::Async::Timer::Countdown->new(
        delay     => $delay,
        on_expire => $on_expire,
    );

    $self->{dispatcher}->add_notifier( $timer );
    $timer->start;

    return $timer;
}

sub _cancel_timer {
    my ( $self, $timer ) = @_;

    if ( defined $timer ) {
        $timer->stop;
        $self->{dispatcher}->remove_notifier( $timer );
    }

    return;
}

sub _retire_stream {
    my ( $self ) = @_;

    if ( defined $self->{connect_timer} ) {
        $self->_cancel_timer( $self->{connect_timer} );
        $self->{connect_timer} = undef;
    }

    $self->{is_accepting} = 0;

    return;
}

sub _invalidate_stream {
    my ( $self, $syscall, $error ) = @_;

    if ( !$self->{is_healthy} ) {
        return;
    }

    $self->_retire_stream;

    for my $timer ( values %{ $self->{timers} } ) {
        $self->_cancel_timer( $timer );
    }
    %{ $self->{timers} } = ();

    while ( my $entry = shift @{ $self->{pending} } ) {
        my $query_id = $entry->[0];
        $self->_emit_event( $query_id, [ $syscall, $error ] );
    }

    for my $query_id ( sort { $a <=> $b } keys %{ $self->{queries} } ) {
        if ( defined $self->{queries}{$query_id} ) {
            $self->_cancel_timer( delete $self->{timers}{$query_id} );
            $self->_emit_event( $query_id, [ $syscall, $error ] );
        }
    }
    %{ $self->{queries} } = ();

    $self->close_socket;

    $self->{is_connected} = 0;
    $self->{is_healthy}   = 0;

    return;
}

sub _read_wire {
    my ( $self, $bufref ) = @_;

    if ( length $$bufref < 2 ) {
        return;
    }

    my $length = unpack( 'n', $$bufref );
    if ( length $$bufref < 2 + $length ) {
        return;
    }

    my $wire = substr( $$bufref, 2, $length );
    substr( $$bufref, 0, 2 + $length, '' );

    return $wire;
}

1;
