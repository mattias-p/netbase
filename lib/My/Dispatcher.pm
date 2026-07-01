package My::Dispatcher;
use v5.26;
use warnings;

use Carp qw( croak );
use IO::Async::Loop;
use My::Tcp;
use My::Udp;
use My::Util qw( brief_event log_exchange );

sub new {
    my ( $class ) = @_;
    my $loop = IO::Async::Loop->new;

    my $obj = {
        loop           => $loop,
        last_socket_id => 0,
        num_pending    => 0,
        socket_ids     => {},      # dest_id => socket_id
        sockets        => {},      # socket_id => socket
        servers        => {},      # socket_id => dest_id
        results        => [],
    };

    return bless $obj, $class;
}

sub add_notifier {
    my ( $self, $notifier ) = @_;

    $self->{loop}->add( $notifier );

    return;
}

sub remove_notifier {
    my ( $self, $notifier ) = @_;

    $notifier    #
      // croak "notifier must not be undef";

    $self->{loop}->remove( $notifier );

    return;
}

sub add_result {
    my ( $self, $exchange_id, $result ) = @_;

    my $socket_id = $exchange_id >> 16;
    exists $self->{sockets}{$socket_id} or croak "unregistered socket";

    push @{ $self->{results} }, [ $exchange_id, $result ];
    $self->{num_pending}--;

    log_exchange $exchange_id, "event %s", brief_event( $result );

    return;
}

sub delay {
    my ( $self, $delay ) = @_;

    my $exchange_id = $self->_new_timer_id;

    my $timer = IO::Async::Timer::Countdown->new(
        delay     => $delay,
        on_expire => sub {
            $self->add_result( $exchange_id, 'TIMEOUT' );
        },
    );

    $self->add_notifier( $timer );
    $timer->start;

    return $exchange_id;
}

sub submit {
    my ( $self, $dest, $query ) = @_;

    my $dest_id = $dest->string;
    my $socket_id;
    my $socket;
    if ( defined( $socket_id = $self->{socket_ids}{$dest_id} ) ) {
        $socket = $self->{sockets}{$socket_id};
    }
    else {
        $socket_id = $self->new_socket_id;
        $socket =
            $dest->{proto} eq 'udp' ? My::Udp->new( $self, $dest, $socket_id )
          : $dest->{proto} eq 'tcp' ? My::Tcp->new( $self, $dest, $socket_id )
          :                           die "unsupported protocol";

        $self->{socket_ids}{$dest_id} = $socket_id;
        $self->{servers}{$socket_id}  = $dest_id;
        $self->{sockets}{$socket_id}  = $socket;
    }

    my $exchange_id = $socket->request( $query );
    if ( !defined $exchange_id ) {
        croak "todo: handle the socket having stopped accepting requests";
    }
    $self->{num_pending}++;

    log_exchange $exchange_id, "requested %s @%s", $query->string, $dest->string;

    return $exchange_id;
}

sub step {
    my ( $self ) = @_;

    if ( $self->{num_pending} ) {
        $self->{loop}->loop_once;
    }

    return $self->{num_pending} > 0 || @{ $self->{results} } > 0;
}

sub next_result {
    my ( $self ) = @_;

    if ( @{ $self->{results} } ) {
        my ( $exchange_id, $result ) = @{ shift @{ $self->{results} } };

        my $socket_id = $exchange_id >> 16;
        my $socket    = $self->{sockets}{$socket_id}    #
          // croak "unregistered socket";

        if ( !$socket->is_healthy ) {
            delete $self->{socket_ids}{ $socket->dest_id };

            if ( !$socket->is_waiting ) {
                delete $self->{servers}{$socket_id};
                delete $self->{sockets}{$socket_id};
                $socket->close_socket;
            }
        }

        return [ $exchange_id, $result ];
    }

    return;
}

sub new_socket_id {
    my ( $self ) = @_;

    return ++$self->{last_socket_id};
}

sub _new_timer_id {
    my ( $self ) = @_;

    my $timer_id =
        $self->{last_timer_id} % 65536 < 65535
      ? $self->{last_timer_id} + 1
      : $self->new_socket_id << 16;

    $self->{last_timer_id} = $timer_id;

    return $timer_id;
}

sub fail_exchange {
    my ( $self, $exchange_id, $syscall, $error ) = @_;

    push @{ $self->{results} }, [ $exchange_id, $syscall, $error ];

    return;
}

1;
