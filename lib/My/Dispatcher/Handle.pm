package My::Dispatcher::Handle;
use v5.26;
use warnings;

use Carp     qw( croak );
use My::Util qw( brief_event log_exchange );

=head1 NAME

My::Dispatcher::Handle

=head1 DESCRIPTION

Dispatcher handles provide an interface for a L<My::Channel> implementation to interact
with a L<My::Dispatcher>.

The constructor is intentionally non-public. L<My::Dispatcher> is the only module intended
to instantiate it.

=cut

sub _new {
    my ( $class, %args ) = @_;

    my $loop        = delete $args{loop};
    my $events      = delete $args{events};
    my $channels    = delete $args{channels};
    my $num_pending = delete $args{num_pending};

    my $obj = {
        loop        => $loop,
        events      => $events,
        channels    => $channels,
        num_pending => $num_pending,
    };

    return bless $obj, $class;
}

=head1 INSTANCE METHODS

=head2 emit_event( $task_id, $event )

Emit an event for a task.

The C<$task_id> must be a task id provided to L<My::Channel/request>.
The C<$event> must be either a L<Zonemaster::LDNS::Packet> or a C<[funcname, errno |
string]> arrayref, where funcname is the name of a syscall or similar, and errno is one
exported by L<Errno>.

=cut

sub emit_event {
    my ( $self, $task_id, $event ) = @_;

    my $channel_id = $task_id >> 16;

    exists $self->{channels}{$channel_id}    #
      or croak "unregistered channel";

    push @{ $self->{events} }, [ $task_id, $event ];
    ${ $self->{num_pending} }--;

    log_exchange $task_id, "event %s", brief_event( $event );

    return;
}

=head2 add_notifier( $notifier )

Add a notifier to the dispatcher's underlying L<IO::Async::Loop>.

=cut

sub add_notifier {
    my ( $self, $notifier ) = @_;

    $self->{loop}->add( $notifier );

    return;
}

=head2 remove_notifier( $notifier )

Remove a notifier from the dispatcher's underlying L<IO::Async::Loop>.

=cut

sub remove_notifier {
    my ( $self, $notifier ) = @_;

    $notifier    #
      // croak "notifier must not be undef";

    $self->{loop}->remove( $notifier );

    return;
}

1;
