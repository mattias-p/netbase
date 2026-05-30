#!/usr/bin/env perl
use v5.26;
use warnings;

use IO::Async::Loop;
use IO::Async::Socket;
use IO::Async::Timer::Countdown;
use IO::Socket::INET;
use Scalar::Util qw( blessed isdual refaddr );
use Socket       qw( SOCK_DGRAM );

use Zonemaster::LDNS::Packet;

our $DNS_PORT = 53;

sub query {
    my ( $qname, $qtype ) = @_;
    return {
        qname  => $qname,
        qtype  => $qtype,
        qclass => 'IN',
    };
}

sub query_to_wire {
    my ( $query, $query_id ) = @_;

    # Build a DNS query packet.
    my $packet = Zonemaster::LDNS::Packet->new( $query->{qname}, $query->{qtype}, 'IN' );

    # Set an ID explicitly so we can reject unrelated replies.
    $packet->id( $query_id );

    # Recursion desired.
    $packet->rd( 1 );

    return $packet->wireformat;
}

sub new_udp_socket {
    my ( $reactor, $server, $socket_id ) = @_;

    my $handle = IO::Socket::INET->new(
        PeerAddr => $server,
        PeerPort => $DNS_PORT,
        Proto    => 'udp',
        Type     => SOCK_DGRAM,
    );

    if ( !defined $handle ) {
        die "Could not create UDP socket to $server:$DNS_PORT: $!";
    }

    my $socket;

    $socket = {
        socket_id => $socket_id,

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

                # Query matching according to RFC 5452
                if ( my $query = $socket->{queries}{$query_id} ) {
                    if ( ( my ( $question ) = $reply->question ) == 1 ) {
                        if (   $question->owner eq $query->{qname}
                            || $question->type eq $query->{qtype}
                            || $question->class eq $query->{qclass} )
                        {
                            my $timer    = delete $socket->{timers}{$query_id};
                            my $timer_id = refaddr $timer ;
                            delete $socket->{queries}{$query_id};
                            delete $socket->{query_ids}{$timer_id};

                            $timer->stop;

                            my $exchange_id = 65536 * $socket->{socket_id} + $reply->id;
                            push @{ $reactor->{results} }, [ $exchange_id, $reply ];
                        }
                        else {
                            warn 'question contents mismatch';
                        }
                    }
                    else {
                        warn 'question count mismatch';

                    }
                }
                else {
                    warn 'query id mismatch';
                }
            },

            on_recv_error => sub {
                my ( $self, $errno ) = @_;

                for my $query_id ( keys %{ $socket->{timers} } ) {
                    my $exchange_id = 65536 * $socket->{socket_id} + $query_id;
                    push @{ $reactor->{results} }, [ $exchange_id, [ 'recv', $errno ] ];
                    $socket->{timers}{$query_id}->stop;
                }

                $socket->{healthy}   = 0;
                $socket->{queries}   = {};
                $socket->{query_ids} = {};
                $socket->{timer_ids} = {};
            },

            on_send_error => sub {
                my ( $self, $errno ) = @_;

                for my $query_id ( keys %{ $socket->{timers} } ) {
                    my $exchange_id = 65536 * $socket->{socket_id} + $query_id;
                    push @{ $reactor->{results} }, [ $exchange_id, [ 'send', $errno ] ];
                    $socket->{timers}{$query_id}->stop;
                }

                $socket->{healthy}   = 0;
                $socket->{queries}   = {};
                $socket->{query_ids} = {};
                $socket->{timer_ids} = {};
            },
        ),
    };

    $reactor->{loop}->add( $socket->{socket} );

    return $socket;
}

sub udp_send {
    my ( $socket, $reactor, $query ) = @_;

    my $timer = IO::Async::Timer::Countdown->new(
        delay => 5,

        on_expire => sub {
            my ( $timer ) = @_;

            my $timer_id = refaddr( $timer );
            my $query_id = delete $socket->{query_ids}{$timer_id};
            delete $socket->{queries}{$query_id};
            delete $socket->{timers}{$query_id};

            my $exchange_id = 65536 * $socket->{socket_id} + $query_id;
            push @{ $reactor->{results} }, [ $exchange_id, [ 'expire', 'TIMEOUT' ] ];
        },
    );

    my $query_id = int rand 65536;
    my $timer_id = refaddr $timer;

    $socket->{queries}{$query_id}   = $query;
    $socket->{timers}{$query_id}    = $timer;
    $socket->{query_ids}{$timer_id} = $query_id;

    $reactor->{loop}->add( $timer );
    $timer->start;
    $socket->{socket}->send( query_to_wire( $query, $query_id ) );

    return $query_id;
}

sub udp_waiting {
    my ( $socket ) = @_;
    return %{ $socket->{queries} };
}

sub new_reactor {
    my $loop = IO::Async::Loop->new;

    return {
        loop           => $loop,
        last_socket_id => 0,
        socket_ids     => {},      # server => socket_id
        sockets        => {},      # socket_id => socket
        servers        => {},      # socket_id => server
        results        => [],
    };
}

sub reactor_send {
    my ( $reactor, $server, $query ) = @_;

    my $socket_id;
    my $socket;
    if ( defined( $socket_id = $reactor->{socket_ids}{$server} ) ) {
        $socket = $reactor->{sockets}{$socket_id};
    }
    else {
        $socket_id = ++$reactor->{last_socket_id};
        $socket    = new_udp_socket( $reactor, $server, $socket_id );

        $reactor->{socket_ids}{$server} = $socket_id;
        $reactor->{servers}{$socket_id} = $server;
        $reactor->{sockets}{$socket_id} = $socket;
    }

    my $query_id = udp_send( $socket, $reactor, $query );

    return 65536 * $socket_id + $query_id;
}

sub reactor_step {
    my ( $reactor ) = @_;

    for my $socket ( values %{ $reactor->{sockets} } ) {
        if ( udp_waiting( $socket ) ) {
            $reactor->{loop}->loop_once;
            return 1;
        }
    }

    return @{ $reactor->{results} } != 0;
}

sub reactor_next_result {
    my ( $reactor ) = @_;

    return shift @{ $reactor->{results} };
}

my $reactor = new_reactor();

my $server      = '1.1.1.1';
my $query       = query( 'example.com', 'A' );
my $exchange_id = reactor_send( $reactor, $server, $query );

say sprintf "%08x: sent", $exchange_id;

while ( reactor_step( $reactor ) ) {
    while ( defined( my $entry = reactor_next_result( $reactor ) ) ) {
        my ( $exchange_id, $result ) = @{$entry};

        if ( blessed $result && blessed $result eq 'Zonemaster::LDNS::Packet' ) {
            printf "%08x: rcode: %s\n", $exchange_id, $result->rcode;
            print "answers:\n";

            for my $rr ( $result->answer ) {
                print "  ", $rr->string, "\n";
            }
        }
        else {
            my ( $op, $code ) = @{$result};
            my $msg =
              isdual $code
              ? sprintf '%s (%d)', $code, $code
              : $code;

            printf "%08x: error: %s: %s\n", $exchange_id, $op, $msg;
        }
    }
}
