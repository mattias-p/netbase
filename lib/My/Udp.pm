package My::Udp;
use v5.26;
use warnings;
use Role::Tiny::With;

with 'My::Channel';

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
use My::Util qw( get_task_id log_exchange );
use Readonly;
use Socket qw( SOCK_DGRAM );
use Zonemaster::LDNS::Packet;

Readonly my $QUERY_ID_UBOUND   => 65536;
Readonly my $STATE_UNCONNECTED => 'unconnected';
Readonly my $STATE_OPEN        => 'open';
Readonly my $STATE_DRAINING    => 'draining';
Readonly my $STATE_CLOSED      => 'closed';
Readonly my $PHASE_SETUP       => 'setup';
Readonly my $PHASE_EXCHANGE    => 'exchange';

=head1 NAME

My::Udp - A class for connected UDP sockets.

=head1 DESCRIPTION

=head2 Instance lifecycle

A L<My::Udp> instance starts accepting requests immediately upon construction. An instance
stops accepting requests if an I/O error occurs, or when it has accepted a maximum number of
requests. Once it has stopped accepting requests, it will never accept a request again.

If there is an error setting up the socket, that is reported in an event for the first
request, and no more requests are accepted after the first one.

=head2 Task lifecycle

A task is created when a L<My::Udp> instance accepts (returns a task id for) a request (a
method call) to send a query (a DNS message).

Once a request is accepted, the query is sent immediately, provided that the socket setup
was successful.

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

=item Mark the channel as not accepting requests.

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

=item Mark the channel as not accepting requests.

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

    my $socket;
    my $setup_error;
    my $state;
    my $obj;
    if ( defined $handle ) {
        $state       = $STATE_OPEN;
        $setup_error = undef;
        $socket      = IO::Async::Socket->new(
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
                    $obj->_terminate_inflight( $reply->id, $reply );
                }
            },

            on_recv_error => sub {
                my ( $self, $errno ) = @_;

                $obj->_stop_accepting;

                if ( !is_udp_path_error( $errno ) ) {
                    $obj->_fail_all_tasks( $PHASE_EXCHANGE, 'recv', $errno );
                }
            },

            on_send_error => sub {
                my ( $self, $errno ) = @_;

                if ( $errno == EMSGSIZE ) {
                    croak "unreachable: request() is responsible for rejecting queries that don't fit";
                }

                $obj->_stop_accepting;

                if ( !is_udp_path_error( $errno ) ) {
                    $obj->_fail_all_tasks( $PHASE_EXCHANGE, 'send', $errno );
                }
            },
        );
    }
    else {
        $state       = $STATE_UNCONNECTED;
        $setup_error = [ $PHASE_SETUP, 'socket', $! ];
        $socket      = undef;
    }

    $obj = {
        socket_id   => $socket_id,
        dest_id     => $dest->string,
        dispatcher  => $dispatcher,
        socket      => $socket,
        setup_error => $setup_error,
        state       => $state,

        queries => {},    # query_id => query | undef
        timers  => {},    # query_id => timer
    };

    if ( defined $socket ) {
        $dispatcher->add_notifier( $socket );
    }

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

    if ( !$self->is_accepting ) {
        return;
    }

    my $query_id = $self->_new_query_id;

    if ( $self->is_unconnected ) {
        $self->_emit_event( $query_id, $self->{setup_error} );

        $self->_stop_accepting;

        return $self->_get_task_id( $query_id );
    }

    my $wire = $query->to_wire( $query_id );

    # TODO: assert that $wire won't cause EMSGSIZE

    $self->{queries}{$query_id} = $query;

    $self->{socket}->send( $wire );

    $self->{timers}{$query_id} = $self->_start_timer(
        $RESPONSE_TIMEOUT_SECONDS,
        sub {
            $self->_terminate_inflight( $query_id, [ $PHASE_EXCHANGE, 'timer', 'TIMEOUT' ] );
        }
    );

    log_exchange $self->_get_task_id( $query_id ), "sent: %s @%s", $query->string, $self->{dest_id};

    if ( $self->_is_exhausted ) {
        $self->_stop_accepting;
    }

    return get_task_id( $self->{socket_id}, $query_id );
}

sub _is_exhausted {
    my ( $self ) = @_;

    return keys %{ $self->{queries} } >= $MAX_TASKS;
}

sub _has_inflight {
    my ( $self ) = @_;

    return %{ $self->{timers} } > 0;
}

sub _stop_accepting {
    my ( $self ) = @_;

    if ( $self->_has_inflight ) {
        $self->_enter_draining;
    }
    else {
        $self->_enter_closed;
    }

    return;
}

sub _enter_draining {
    my ( $self ) = @_;

    if ( !$self->is_open ) {
        croak "illegal state transition";
    }

    $self->{state} = $STATE_DRAINING;

    return;
}

sub _enter_closed {
    my ( $self ) = @_;

    if ( $self->is_closed ) {
        croak "illegal state transition";
    }

    if ( %{ $self->{timers} } ) {
        croak "cannot enter closed state while there are inflight queries";
    }

    if ( defined $self->{socket} ) {
        $self->{socket}->close_now;    # also removes notifier from dispatcher
    }
    $self->{state} = $STATE_CLOSED;

    return;
}

sub is_accepting {
    my ( $self ) = @_;

    return $self->is_unconnected || $self->is_open;
}

sub is_unconnected {
    my ( $self ) = @_;

    return $self->{state} eq $STATE_UNCONNECTED;
}

sub is_open {
    my ( $self ) = @_;

    return $self->{state} eq $STATE_OPEN;
}

sub is_draining {
    my ( $self ) = @_;

    return $self->{state} eq $STATE_DRAINING;
}

sub is_closed {
    my ( $self ) = @_;

    return $self->{state} eq $STATE_CLOSED;
}

=head2 dest_id

Get a string representation of the server address.

=cut

sub dest_id {
    my ( $self ) = @_;

    return $self->{dest_id};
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

sub _get_task_id {
    my ( $self, $query_id ) = @_;

    return get_task_id( $self->{socket_id}, $query_id );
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

    $timer->stop;
    $self->{dispatcher}->remove_notifier( $timer );

    return;
}

sub _terminate_inflight {
    my ( $self, $query_id, $event ) = @_;

    $self->_emit_event( $query_id, $event );

    my $timer = delete $self->{timers}{$query_id};
    $self->_cancel_timer( $timer );

    if ( $self->is_draining && !$self->_has_inflight ) {
        $self->_enter_closed;
    }

    return;
}

sub _emit_event {
    my ( $self, $query_id, $event ) = @_;

    # Mark as reported, and protect against reuse
    $self->{queries}{$query_id} = undef;

    $self->{dispatcher}->emit_event( $self->_get_task_id( $query_id ), $event );

    return;
}

sub _fail_all_tasks {
    my ( $self, $phase, $syscall, $errno ) = @_;

    for my $query_id ( sort keys %{ $self->{timers} } ) {
        $self->_terminate_inflight( $query_id, [ $phase, $syscall, $errno ] );
    }

    return;
}

1;
