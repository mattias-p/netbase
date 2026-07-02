package My::Dispatcher;
use v5.26;
use warnings;

use Carp qw( croak );
use IO::Async::Loop;
use My::Dispatcher::Handle;
use Role::Tiny ();

=head1 NAME

My::Dispatcher - A class for multiplexing multiple requests across multiple sockets 

=head1 DESCRIPTION

=head1 CONSTRUCTORS

=head2 new()

Construct a new instance.

C<$channel_factory> is a coderef that takes a L<My::Dispatcher::Handle, a
L<My::Destination> and a channel id, and returns a L<My::Channel> instance.

The C<$channel_factory> is called whenever a new channel is needed. Channels for the same
destination are reused until they stop accepting new requests. The next time a query to
the same destination is requested, C<$channel_factory> is called again.

Every time an event is collected, the dispatcher checks if the channel that produced it is
draining or closed or neither. If draining, it is kept around to produce its last events,
but not given any more requests. If closed, the dispatcher drops it.

=cut

sub new {
    my ( $class, $channel_factory ) = @_;

    my $num_pending = 0;

    my $obj = {
        channel_factory    => $channel_factory,
        loop               => IO::Async::Loop->new,
        num_pending        => \$num_pending,
        events             => [],
        channels           => {},                     # channel_id => channel
        dest_ids           => {},                     # channel_id => dest_id
        active_channel_ids => {},                     # dest_id => channel_id
        last_socket_id     => 0,
    };

    return bless $obj, $class;
}

=head1 INSTANCE METHODS

=head2 step

Perform a single wait loop.

Returns immediately if there are no outstanding tasks.

Returns a boolean indicating whether additional calls to L</step> or L</next_event> are
needed.

=cut

sub step {
    my ( $self ) = @_;

    if ( ${ $self->{num_pending} } ) {
        $self->{loop}->loop_once;
    }

    return ${ $self->{num_pending} } || @{ $self->{events} };
}

=head2 next_event

Get the next event.

Returns a C<[task id, event]> arrayref, or C<undef> if there are no more events to collect
at this moment.

=cut

sub next_event {
    my ( $self ) = @_;

    if ( @{ $self->{events} } ) {
        my ( $task_id, $event ) = @{ shift @{ $self->{events} } };

        my $channel_id = $task_id >> 16;
        my $channel    = $self->{channels}{$channel_id}    #
          // croak "unregistered channel";

        if (   !$channel->is_accepting
            && exists $self->{active_channel_ids}
            && $self->{active_channel_ids} == $channel_id )
        {
            my $dest_id = $self->{dest_ids}{$channel_id};
            delete $self->{active_channel_ids}{$dest_id};
        }

        if ( $channel->is_closed ) {
            delete $self->{dest_ids}{$channel_id};
            delete $self->{channels}{$channel_id};
        }

        return [ $task_id, $event ];
    }

    return;
}

=head2 request( $dest, $query )

Request an exchange towards $dest for $query.

Returns a task id without blocking.

The task id is guaranteed to produce exactly one event via L</next_event> within a bounded
time, provided that L</step> is being polled.

The maximum delay depends on the channel type, configuration, and internal state. E.g., a
connection may need to be established before the actual exchange takes place, and the
connection and exhange may be covered by independent deadlines.

=cut

sub request {
    my ( $self, $dest, $query ) = @_;

    my $task_id = $self->_get_channel( $dest )->request( $query );
    if ( !defined $task_id ) {
        delete $self->{active_channel_ids}{ $dest->string };
        $task_id = $self->_get_channel( $dest )->request( $query );
    }

    ${ $self->{num_pending} }++;

    return $task_id;
}

=head2 delay( $delay )

Schedule a timer event.

The $delay is a number in seconds.

At the end of the delay a 'TIMEOUT' event is emitted.

=cut

sub delay {
    my ( $self, $delay ) = @_;

    my $task_id = $self->_new_timer_id;

    my $timer = IO::Async::Timer::Countdown->new(
        delay     => $delay,
        on_expire => sub {
            $self->emit_event( $task_id, [ 'delay', 'TIMEOUT' ] );
        },
    );

    $self->add_notifier( $timer );
    $timer->start;

    return $task_id;
}

sub _new_channel_id {
    my ( $self ) = @_;

    return ++$self->{last_socket_id};
}

sub _new_timer_id {
    my ( $self ) = @_;

    my $timer_id =
        $self->{last_timer_id} % 65536 < 65535
      ? $self->{last_timer_id} + 1
      : $self->_new_channel_id << 16;

    $self->{last_timer_id} = $timer_id;

    return $timer_id;
}

sub _get_channel {
    my ( $self, $dest ) = @_;

    my $channel_id = $self->{active_channel_ids}{ $dest->string };
    if ( !defined $channel_id ) {
        $channel_id = $self->_new_channel_id;
        my $handle = My::Dispatcher::Handle->_new(
            num_pending => $self->{num_pending},
            channels    => $self->{channels},
            events      => $self->{events},
            loop        => $self->{loop},
        );

        my $channel = $self->{channel_factory}->( $handle, $dest, $channel_id );
        croak '$channel_factory returned a value that is not a My::Channel'
          unless Role::Tiny::does_role( $channel, 'My::Channel' );

        my $dest_id = $dest->string;
        $self->{active_channel_ids}{$dest_id} = $channel_id;
        $self->{dest_ids}{$channel_id}        = $dest_id;
        $self->{channels}{$channel_id}        = $channel;
    }

    return $self->{channels}{$channel_id};
}

1;
