#!/usr/bin/env perl
use v5.26;
use warnings;

use IO::Async::Loop;
use IO::Async::Socket;
use IO::Async::Timer::Countdown;
use IO::Socket::INET;
use Socket qw(SOCK_DGRAM);

use Zonemaster::LDNS::Packet;

my $server = '9.9.9.9';    # Quad9
my $port   = 53;           # classic DNS over UDP
my $qname  = shift // 'example.com';
my $qtype  = shift // 'A';

my $loop = IO::Async::Loop->new;

# Build a DNS query packet.
my $query = Zonemaster::LDNS::Packet->new( $qname, $qtype, 'IN' );

# Set an ID explicitly so we can reject unrelated replies.
my $query_id = int rand 65536;
$query->id( $query_id );

# Recursion desired.
$query->rd( 1 );

# Create the UDP socket outside IO::Async, so we do not call
# IO::Async::Socket->connect(), which is Future-based.
my $udp = IO::Socket::INET->new(
    PeerAddr => $server,
    PeerPort => $port,
    Proto    => 'udp',
    Type     => SOCK_DGRAM,
) or die "Could not create UDP socket to $server:$port: $!";

my $finished = 0;
my $exitcode = 1;

my $socket;
my $timer;
my $done = 0;

$socket = IO::Async::Socket->new(
    handle    => $udp,
    autoflush => 1,

    on_recv => sub {
        my ( $self, $dgram, $addr ) = @_;

        my $reply = eval { Zonemaster::LDNS::Packet->new_from_wireformat( $dgram ); };

        if ( !$reply ) {
            warn "Could not parse DNS reply: $@";
            return;
        }

        # Ignore packets that do not match our query.
        return if $reply->id != $query_id;

        $finished = 1;
        $exitcode = 0;

        print "rcode: ", $reply->rcode, "\n";
        print "answers:\n";

        for my $rr ( $reply->answer ) {
            print "  ", $rr->string, "\n";
        }

        $timer->stop if $timer;
        $done = 1;
    },

    on_recv_error => sub {
        my ( $self, $errno ) = @_;
        warn "recv failed: $errno\n";
        $finished = 1;
        $done     = 1;
    },

    on_send_error => sub {
        my ( $self, $errno ) = @_;
        warn "send failed: $errno\n";
        $finished = 1;
        $done     = 1;
    },
);

$timer = IO::Async::Timer::Countdown->new(
    delay => 5,

    on_expire => sub {
        return if $finished;
        warn "timeout waiting for DNS response from $server\n";
        $finished = 1;
        $done     = 1;
    },
);

$loop->add( $socket );
$loop->add( $timer );

$timer->start;

$socket->send( $query->wireformat );

while ( !$done ) {
    $loop->loop_once;
}

exit $exitcode;
