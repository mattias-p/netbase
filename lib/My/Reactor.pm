package My::Reactor;
use v5.26;
use warnings;

use IO::Async::Loop;
use My::Udp;

sub new {
    my ( $class ) = @_;
    my $loop = IO::Async::Loop->new;

    my $obj = {
        loop           => $loop,
        last_socket_id => 0,
        socket_ids     => {},      # server => socket_id
        sockets        => {},      # socket_id => socket
        servers        => {},      # socket_id => server
        results        => [],
    };

    return bless $obj, $class;
}

sub add_notifier {
    my ( $self, $notifier ) = @_;

    $self->{loop}->add( $notifier );

    return;
}

sub add_result {
    my ( $self, $exchange_id, $result ) = @_;

    push @{ $self->{results} }, [ $exchange_id, $result ];

    return;
}

sub submit {
    my ( $self, $server, $query ) = @_;

    my $socket_id;
    my $socket;
    if ( defined( $socket_id = $self->{socket_ids}{$server} ) ) {
        $socket = $self->{sockets}{$socket_id};
    }
    else {
        $socket_id = ++$self->{last_socket_id};
        $socket    = My::Udp->new( $self, $server, $socket_id );

        $self->{socket_ids}{$server} = $socket_id;
        $self->{servers}{$socket_id} = $server;
        $self->{sockets}{$socket_id} = $socket;
    }

    my $query_id = $socket->transmit( $self, $query );

    return 65536 * $socket_id + $query_id;
}

sub step {
    my ( $self ) = @_;

    for my $socket ( values %{ $self->{sockets} } ) {
        if ( $socket->is_waiting ) {
            $self->{loop}->loop_once;
            return 1;
        }
    }

    return @{ $self->{results} } != 0;
}

sub next_result {
    my ( $self ) = @_;

    return shift @{ $self->{results} };
}

1;
