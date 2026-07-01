#!/usr/bin/env perl
use v5.26;
use warnings;

use Scalar::Util qw( blessed isdual );
use My::Destination;
use My::Query;
use My::Dispatcher;
use My::Resubmit;
use My::Util qw( log_exchange );

my $reactor;
$reactor = My::Dispatcher->new();
$reactor = My::Resubmit->new( $reactor );

do {
    my $dest        = My::Destination->new( '9.9.9.9', 'tcp' );
    my $query       = My::Query->new( 'exempel.se', 'SOA' );
    my $exchange_id = $reactor->submit( $dest, $query );
    log_exchange $exchange_id, "submitted";
};

do {
    my $dest        = My::Destination->new( '9.9.9.9', 'udp' );
    my $query       = My::Query->new( 'wiki.paivarinta.se', 'A' );
    my $exchange_id = $reactor->submit( $dest, $query );
    log_exchange $exchange_id, "submitted";
};

while ( $reactor->step ) {
    while ( defined( my $entry = $reactor->next_result ) ) {
        my ( $exchange_id, $result ) = @{$entry};

        if ( blessed $result && blessed $result eq 'Zonemaster::LDNS::Packet' ) {
            log_exchange $exchange_id, "response: %s", $result->rcode;
            for my $rr ( $result->answer ) {
                log_exchange $exchange_id, "answer: %s", $rr->string;
            }
        }
        else {
            my ( $op, $code ) = @{$result};
            my $msg =
              isdual $code
              ? sprintf '%s (%d)', $code, $code
              : $code;

            log_exchange $exchange_id, "error: %s: %s", $op, $msg;
        }
    }
}
