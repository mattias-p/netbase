#!/usr/bin/env perl
use v5.26;
use warnings;

use Scalar::Util qw( blessed isdual );
use My::Query;
use My::Destination;
use My::Reactor;
use My::Resubmit;

my $reactor;
$reactor = My::Reactor->new();
$reactor = My::Resubmit->new( $reactor );

my $dest        = My::Destination->new( '9.9.9.9', 'tcp' );
my $query       = My::Query->new( 'exempel.se', 'SOA' );
my $exchange_id = $reactor->submit( $dest, $query );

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
