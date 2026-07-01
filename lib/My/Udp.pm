package My::Udp;
use v5.26;
use warnings;

use Carp  qw( croak );
use Errno qw(
  ECONNREFUSED
  EHOSTUNREACH
  ENETUNREACH
  EHOSTDOWN
  ENETDOWN
  EACCES
  EPERM
  EMSGSIZE
);
use IO::Async::Socket;
use IO::Async::Timer::Countdown;
use IO::Socket::INET;
use My::Query;
use My::Util qw( get_task_id );
use Readonly;
use Scalar::Util qw( refaddr );
use Socket       qw( SOCK_DGRAM );
use Zonemaster::LDNS::Packet;

Readonly my $QUERY_ID_UBOUND => 65536;

=head1 NAME

My::Udp - A class for connected UDP sockets.

=head1 DESCRIPTION

=head2 Instance lifecycle

Upon construction, a L<My::Udp> instance immediately opens a UDP socket connected to its server.

A L<My::Udp> instance starts accepting requests immediately upon construction. An instance
stops accepting requests if an I/O error occurs, or when it has accepted a maximum number of
requests. Once it has stopped accepting requests, it will never accept a request again.

=head2 Task lifecycle

A task is created when a L<My::Udp> instance accepts (returns a task id for) a request (a
method call) to send a query (a DNS message).

Once a request is accepted, the query is sent immediately.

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

=item Path-level strategy

This strategy is applicable for the following errnos from send/recv:

=over 4

=item ECONNREFUSED

=item EHOSTUNREACH

=item ENETUNREACH

=item EHOSTDOWN

=item ENETDOWN

=item EACCES

=item EPERM

=back

N.b., including EACCES and EPERM here means we'll get some false positives related to
local policy. The alternative would be excluding them and getting false negatives.

Steps:

=over 4

=item Mark the L<My::Udp> instance as not accepting requests.

=back

=item Query-level strategy

This strategy is applicable for response timeouts.

Steps:

=over 4

=item Terminate the task with an event representing timeout.

=back

=item Socket-level strategy

This strategy is applicable for any error that is neither path-level nor query-level.

Steps:

=over 4

=item Terminate each outstanding tasks with an event representing the error.

=item Mark the L<My::Udp> instance as not accepting requests.

=item Mark the L<My::Udp> instance as unhealthy.

=back

=back

=head1 GLOBAL VARIABLES

=head2 $DNS_PORT

The port number DNS servers listen on.

=cut

our $DNS_PORT = 53;

=head2 $MAX_TASKS

Maximum number of requests to be accepted over the lifetime of a single instance.

Must be strictly less than $QUERY_ID_UBOUND.

=cut

our $MAX_TASKS = 32768;    # Must be strictly smaller than $QUERY_ID_UBOUND

=head2 $RESPONSE_TIMEOUT_SECONDS

The maximum time allowed between sending of a request and the reception of its response.

=cut

our $RESPONSE_TIMEOUT_SECONDS = 15;

=head1 CONSTRUCTORS

=head2 new( $dispatcher, $dest, $socket_id )

Constructs a new instance and opens a connected UDP socket.

Arguments:

=over 4

=item C<$dispatcher> - a L<My::Dispatcher>. Drives the processing.

=item C<$dest> - a L<My::Destination>. The server to connect to.

=item C<$socket_id> - an unsigned integer. The socket id to tag all issued task ids with.

=back

=cut

sub new {
    my ( $class, $dispatcher, $dest, $socket_id ) = @_;

    my $handle = IO::Socket::INET->new(
        PeerAddr => $dest->addr,
        PeerPort => $DNS_PORT,
        Proto    => 'udp',
        Type     => SOCK_DGRAM,
    );

    if ( !defined $handle ) {
        my $addr = $dest->addr;
        die sprintf( "Could not create UDP socket to %s port %d: %s", $dest->string, $DNS_PORT, $! );
    }

    my $obj;

    $obj = {
        socket_id  => $socket_id,
        dest_id    => $dest->string,
        dispatcher => $dispatcher,

        is_accepting => 1,
        is_healthy   => 1,
        queries      => {},    # query_id => query
        timers       => {},    # query_id => timer
        query_ids    => {},    # timer_id => query_id

        socket => IO::Async::Socket->new(
            handle    => $handle,
            autoflush => 1,

            on_recv => sub {
                my ( $self, $dgram, $addr ) = @_;

                my $reply = eval { Zonemaster::LDNS::Packet->new_from_wireformat( $dgram ); };

                if ( !$reply ) {
                    warn "Could not parse DNS reply: $@";
                    return;
                }

                my $query_id = $reply->id;
                my $query    = $obj->{queries}{$query_id};

                if ( defined $query && $query->matches_question( $reply ) ) {
                    my $timer    = delete $obj->{timers}{$query_id};
                    my $timer_id = refaddr $timer ;
                    $obj->{queries}{$query_id} = undef;
                    delete $obj->{query_ids}{$timer_id};

                    $timer->stop;
                    $dispatcher->remove_notifier( $timer );

                    my $exchange_id = get_task_id( $obj->{socket_id}, $reply->id );
                    $dispatcher->add_result( $exchange_id, $reply );
                }
            },

            on_recv_error => sub {
                my ( $self, $errno ) = @_;

                if ( is_udp_path_error( $errno ) ) {
                    $obj->_retire;
                }
                else {
                    $obj->_invalidate( 'recv', $errno );
                }
            },

            on_send_error => sub {
                my ( $self, $errno ) = @_;

                if ( $errno == EMSGSIZE ) {
                    croak "unreachable: request() is responsible for rejecting queries that don't fit";
                }
                elsif ( is_udp_path_error( $errno ) ) {
                    $obj->_retire;
                }
                else {
                    $obj->_invalidate( 'send', $errno );
                }
            },
        ),
    };

    $dispatcher->add_notifier( $obj->{socket} );

    return bless $obj, $class;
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
        return;
    }

    my $query_id = int rand $QUERY_ID_UBOUND;
    for ( 0 .. $QUERY_ID_UBOUND ) {
        last if !exists $self->{queries}{$query_id};
        $query_id = ( $query_id + 1 ) % $QUERY_ID_UBOUND;
    }

    my $wire = $query->to_wire( $query_id );

    # TODO: assert that $wire won't cause EMSGSIZE

    my $timer = IO::Async::Timer::Countdown->new(
        delay => $RESPONSE_TIMEOUT_SECONDS,

        on_expire => sub {
            my ( $timer ) = @_;

            my $timer_id = refaddr( $timer );
            my $query_id = delete $self->{query_ids}{$timer_id};
            $self->{queries}{$query_id} = undef;
            delete $self->{timers}{$query_id};

            $self->{dispatcher}->remove_notifier( $timer );

            my $exchange_id = get_task_id( $self->{socket_id}, $query_id );
            $self->{dispatcher}->add_result( $exchange_id, [ 'expire', 'TIMEOUT' ] );
        },
    );

    my $timer_id = refaddr $timer;

    $self->{queries}{$query_id}   = $query;
    $self->{timers}{$query_id}    = $timer;
    $self->{query_ids}{$timer_id} = $query_id;

    $self->{dispatcher}->add_notifier( $timer );
    $timer->start;
    $self->{socket}->send( $wire );

    my $exchange_id = get_task_id( $self->{socket_id}, $query_id );

    if ( scalar keys %{ $self->{queries} } >= $MAX_TASKS ) {
        $self->{is_accepting} = 0;
    }

    return $exchange_id;
}

=head2 is_healthy

Check whether the instance is healthy.

An unhealthy instance will never emit an event again.

=cut

sub is_healthy {
    my ( $self ) = @_;

    return $self->{is_healthy};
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

Return the underlying L<IO::Async::Socket>, or C<undef> if the connection is not open.

=cut

sub socket {
    my ( $self ) = @_;

    return $self->{socket};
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

    if ( defined $self->{socket} ) {
        $self->{dispatcher}->remove_notifier( $self->{socket} );
        $self->{socket}->close_now;
        $self->{socket} = undef;
    }

    return;
}

sub _retire {
    my ( $self ) = @_;

    $self->{is_accepting} = 0;

    return;
}

sub _invalidate {
    my ( $self, $syscall, $errno ) = @_;

    for my $query_id ( keys %{ $self->{timers} } ) {
        $self->_cancel( $query_id, $syscall, $errno );
    }

    $self->{is_healthy}   = 0;
    $self->{is_accepting} = 0;
    %{ $self->{queries} }   = ();
    %{ $self->{query_ids} } = ();
    %{ $self->{timers} }    = ();

    $self->close_socket;

    return;
}

sub _cancel {
    my ( $self, $query_id, $syscall, $errno ) = @_;

    my $exchange_id = get_task_id( $self->{socket_id}, $query_id );
    $self->{dispatcher}->add_result( $exchange_id, [ $syscall, $errno ] );
    my $timer = $self->{timers}{$query_id};

    $timer->stop;
    $self->{dispatcher}->remove_notifier( $timer );

    return;
}

sub is_udp_path_error {
    my ( $errno ) = @_;

    return
         $errno eq ECONNREFUSED
      || $errno eq EHOSTUNREACH
      || $errno eq ENETUNREACH
      || $errno eq EHOSTDOWN
      || $errno eq ENETDOWN
      || $errno eq EACCES    # could also be caused by local policy violation
      || $errno eq EPERM;    # could also be caused by local policy violation
}

1;
