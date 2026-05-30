#!/usr/bin/env perl
use v5.26;
use warnings;

use IO::Async::Loop;
use IO::Async::Socket;
use IO::Async::Timer::Countdown;
use IO::Socket::INET;
use Scalar::Util qw( refaddr );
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

my $exitcode = 1;

sub new_udp_socket {
    my ( $reactor, $server ) = @_;

    # Create the UDP socket outside IO::Async, so we do not call
    # IO::Async::Socket->connect(), which is Future-based.
    my $handle = IO::Socket::INET->new(
        PeerAddr => $server,
        PeerPort => $DNS_PORT,
        Proto    => 'udp',
        Type     => SOCK_DGRAM,
    );

    if ( !defined $handle ) {
        die "Could not create UDP socket to $server:$DNS_PORT: $!";
    }

    my $udp;

    $udp = {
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
                if ( my $query = $udp->{queries}{$query_id} ) {
                    if ( ( my ( $question ) = $reply->question ) == 1 ) {
                        if (   $question->owner eq $query->{qname}
                            || $question->type eq $query->{qtype}
                            || $question->class eq $query->{qclass} )
                        {
                            my $timer    = delete $udp->{timers}{$query_id};
                            my $timer_id = refaddr $timer ;
                            delete $udp->{queries}{$query_id};
                            delete $udp->{query_ids}{$timer_id};

                            $timer->stop;

                            $exitcode = 0;

                            printf "id:    %04x\n", $reply->id;
                            printf "rcode: %s\n",   $reply->rcode;
                            print "answers:\n";

                            for my $rr ( $reply->answer ) {
                                print "  ", $rr->string, "\n";
                            }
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
                warn "recv failed: $errno\n";
                $udp->{healthy} = 0;
            },

            on_send_error => sub {
                my ( $self, $errno ) = @_;
                warn "send failed: $errno\n";
                $udp->{healthy} = 0;
            },
        ),
    };

    $reactor->{loop}->add( $udp->{socket} );

    return $udp;
}

sub udp_send {
    my ( $udp, $reactor, $query ) = @_;

    my $timer = IO::Async::Timer::Countdown->new(
        delay => 5,

        on_expire => sub {
            my ( $timer ) = @_;

            my $timer_id = refaddr( $timer );
            my $query_id = delete $udp->{query_ids}{$timer_id};
            delete $udp->{queries}{$query_id};
            delete $udp->{timers}{$query_id};
        },
    );

    my $query_id = int rand 65536;
    my $timer_id = refaddr $timer;

    $udp->{queries}{$query_id}   = $query;
    $udp->{timers}{$query_id}    = $timer;
    $udp->{query_ids}{$timer_id} = $query_id;

    $reactor->{loop}->add( $timer );
    $timer->start;
    $udp->{socket}->send( query_to_wire( $query, $query_id ) );

    return $query_id;
}

sub udp_waiting {
    my ( $udp ) = @_;
    return $udp->{healthy} && %{ $udp->{queries} };
}

sub new_reactor {
    my $loop = IO::Async::Loop->new;

    return {
        loop           => $loop,
        last_socket_id => 0,
        socket_ids     => {},      # server => socket_id
        sockets        => {},      # socket_id => socket
        servers        => {},      # socket_id => server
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
        $socket    = new_udp_socket( $reactor, $server );
        $socket_id = ++$reactor->{last_socket_id};

        $reactor->{socket_ids}{$server} = $socket_id;
        $reactor->{servers}{$socket_id} = $server;
        $reactor->{sockets}{$socket_id} = $socket;
    }

    my $query_id = udp_send( $socket, $reactor, $query );

    return 65536 * $socket_id + $query_id;
}

sub reactor_waiting {
    my ( $reactor ) = @_;

    for my $socket ( values %{ $reactor->{sockets} } ) {
        if ( udp_waiting( $socket ) ) {
            return 1;
        }
    }

    return;
}

my $reactor = new_reactor();

my $server      = '9.9.9.9';
my $query       = query( 'example.com', 'A' );
my $exchange_id = reactor_send( $reactor, $server, $query );

say sprintf "%08x", $exchange_id;

while ( reactor_waiting( $reactor ) ) {
    $reactor->{loop}->loop_once;
}

exit $exitcode;
