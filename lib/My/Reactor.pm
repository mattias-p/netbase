package My::Reactor;
use v5.26;
use warnings;

use IO::Async::Loop;
use My::Udp;
use My::Tcp;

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

    $self->{loop}->remove( $notifier );

    return;
}

sub add_result {
    my ( $self, $exchange_id, $result ) = @_;

    push @{ $self->{results} }, [ $exchange_id, $result ];
    $self->{num_pending}--;

    return;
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

    my $query_id = $socket->transmit( $self, $query );
    $self->{num_pending}++;

    return 65536 * $socket_id + $query_id;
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
        my $socket    = $self->{sockets}{$socket_id};

        if ( !$socket->is_healthy ) {
            delete $self->{socket_ids}{ $socket->dest_id };

            if ( !$socket->is_waiting ) {
                delete $self->{servers}{$socket_id};
                delete $self->{sockets}{$socket_id};
                $self->{loop}->remove( $socket->socket );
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

1;
