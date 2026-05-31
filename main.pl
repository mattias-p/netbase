#!/usr/bin/env perl
use v5.26;
use warnings;

use Scalar::Util qw( blessed isdual );
use My::Query;
use My::Reactor;

my $reactor = My::Reactor->new();

my $server      = '1.1.1.1';
my $query       = My::Query->new( 'example.com', 'A' );
my $exchange_id = $reactor->submit( $server, $query );

say sprintf "%08x: sent", $exchange_id;

while ( $reactor->step ) {
    while ( defined( my $entry = $reactor->next_result ) ) {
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
