package My::Dispatcher;
use v5.26;
use warnings;

use Carp qw( croak );
use IO::Async::Loop;
use My::Dispatcher::Handle;
use My::Tcp;
use My::Udp;

=head1 CONSTRUCTORS

=cut

sub new {
    my ( $class ) = @_;

    my $num_pending = 0;

    my $obj = {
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

=cut

sub step {
    my ( $self ) = @_;

    if ( ${ $self->{num_pending} } ) {
        $self->{loop}->loop_once;
    }

    return ${ $self->{num_pending} } || @{ $self->{events} };
}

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
        my $handle = My::Dispatcher::Handle->new(
            num_pending => $self->{num_pending},
            channels    => $self->{channels},
            events      => $self->{events},
            loop        => $self->{loop},
        );
        my $channel =
            $dest->{proto} eq 'udp' ? My::Udp->new( $handle, $dest, $channel_id )
          : $dest->{proto} eq 'tcp' ? My::Tcp->new( $handle, $dest, $channel_id )
          :                           die "unsupported protocol";
        my $dest_id = $dest->string;
        $self->{active_channel_ids}{$dest_id} = $channel_id;
        $self->{dest_ids}{$channel_id}        = $dest_id;
        $self->{channels}{$channel_id}        = $channel;
    }

    return $self->{channels}{$channel_id};
}

1;
