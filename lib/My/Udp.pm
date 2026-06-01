package My::Udp;
use v5.26;
use warnings;

use My::Query;
use My::Util qw( get_task_id );
use IO::Async::Socket;
use IO::Async::Timer::Countdown;
use IO::Socket::INET;
use Scalar::Util qw( refaddr );
use Socket       qw( SOCK_DGRAM );

use Zonemaster::LDNS::Packet;

our $DNS_PORT = 53;

sub new {
    my ( $class, $reactor, $dest, $socket_id ) = @_;

    my $handle = IO::Socket::INET->new(
        PeerAddr => $dest->addr,
        PeerPort => $DNS_PORT,
        Proto    => 'udp',
        Type     => SOCK_DGRAM,
    );

    if ( !defined $handle ) {
        my $addr = $dest->addr;
        die "Could not create UDP socket to $addr:$DNS_PORT: $!";
    }

    my $obj;

    $obj = {
        socket_id => $socket_id,
        dest_id   => $dest->string,

        healthy   => 1,
        queries   => {},    # query_id => query
        timers    => {},    # query_id => timer
        query_ids => {},    # timer_id => query_id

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
                    delete $obj->{queries}{$query_id};
                    delete $obj->{query_ids}{$timer_id};

                    $timer->stop;
                    $reactor->remove_notifier( $timer );

                    my $exchange_id = get_task_id( $obj->{socket_id}, $reply->id );
                    $reactor->add_result( $exchange_id, $reply );
                }
            },

            on_recv_error => sub {
                my ( $self, $errno ) = @_;

                for my $query_id ( keys %{ $obj->{timers} } ) {
                    my $exchange_id = get_task_id( $obj->{socket_id}, $query_id );
                    $reactor->add_result( $exchange_id, [ 'recv', $errno ] );
                    my $timer = $obj->{timers}{$query_id};

                    $timer->stop;
                    $reactor->remove_notifier( $timer );
                }

                $obj->{healthy}   = 0;
                $obj->{queries}   = {};
                $obj->{query_ids} = {};
                $obj->{timers}    = {};
            },

            on_send_error => sub {
                my ( $self, $errno ) = @_;

                for my $query_id ( keys %{ $obj->{timers} } ) {
                    my $exchange_id = get_task_id( $obj->{socket_id}, $query_id );
                    $reactor->add_result( $exchange_id, [ 'send', $errno ] );
                    my $timer = $obj->{timers}{$query_id};

                    $timer->stop;
                    $reactor->remove_notifier( $timer );
                }

                $obj->{healthy}   = 0;
                $obj->{queries}   = {};
                $obj->{query_ids} = {};
                $obj->{timers}    = {};
            },
        ),
    };

    $reactor->add_notifier( $obj->{socket} );

    return bless $obj, $class;
}

sub socket {
    my ( $self ) = @_;

    $self->{socket};
}

sub is_healthy {
    my ( $self ) = @_;

    $self->{healthy};
}

sub dest_id {
    my ( $self ) = @_;

    $self->{dest_id};
}

sub request {
    my ( $self, $reactor, $query ) = @_;

    my $timer = IO::Async::Timer::Countdown->new(
        delay => 5,

        on_expire => sub {
            my ( $timer ) = @_;

            my $timer_id = refaddr( $timer );
            my $query_id = delete $self->{query_ids}{$timer_id};
            delete $self->{queries}{$query_id};
            delete $self->{timers}{$query_id};

            $reactor->remove_notifier( $timer );

            my $exchange_id = get_task_id( $self->{socket_id}, $query_id );
            $reactor->add_result( $exchange_id, [ 'expire', 'TIMEOUT' ] );
        },
    );

    my $query_id = int rand 65536;
    for ( 0 .. 65536 ) {
        last if !exists $self->{queries}{$query_id};
        $query_id = ( $query_id + 1 ) % 65536;
    }

    my $timer_id = refaddr $timer;

    $self->{queries}{$query_id}   = $query;
    $self->{timers}{$query_id}    = $timer;
    $self->{query_ids}{$timer_id} = $query_id;

    $reactor->add_notifier( $timer );
    $timer->start;
    $self->{socket}->send( $query->to_wire( $query_id ) );

    my $exchange_id = get_task_id( $self->{socket_id}, $query_id );

    return $exchange_id;
}

sub is_waiting {
    my ( $self ) = @_;

    return %{ $self->{queries} };
}

1;
