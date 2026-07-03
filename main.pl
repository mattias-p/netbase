#!/usr/bin/env perl
use v5.26;
use warnings;

use Scalar::Util qw( blessed isdual );
use My::Destination;
use My::Query;
use My::Dispatcher;
use My::Retry;
use My::Tcp;
use My::Udp;
use My::Util qw( log_exchange );

sub make_channel {
    my ( $handle, $dest, $channel_id ) = @_;

    return
        $dest->{proto} eq 'udp' ? My::Udp->new( $handle, $dest, $channel_id )
      : $dest->{proto} eq 'tcp' ? My::Tcp->new( $handle, $dest, $channel_id )
      :                           die "unsupported protocol";
}

my $dispatcher;
$dispatcher = My::Dispatcher->new( \&make_channel );
$dispatcher = My::Retry->new( $dispatcher );

do {
    my $dest        = My::Destination->new( '9.9.9.9', 'tcp' );
    my $query       = My::Query->new( 'exempel.se', 'SOA' );
    my $exchange_id = $dispatcher->request( $dest, $query );
};

do {
    my $dest        = My::Destination->new( '9.9.9.9', 'udp' );
    my $query       = My::Query->new( 'wiki.paivarinta.se', 'A' );
    my $exchange_id = $dispatcher->request( $dest, $query );
};

while ( $dispatcher->step ) {
    while ( defined( my $entry = $dispatcher->next_event ) ) {
        my ( $exchange_id, $result ) = @{$entry};

        if ( blessed $result && blessed $result eq 'Zonemaster::LDNS::Packet' ) {
            log_exchange $exchange_id, "response: %s", $result->rcode;
            for my $rr ( $result->answer ) {
                log_exchange $exchange_id, "answer: %s", $rr->string;
            }
        }
        else {
            my ( $phase, $op, $code ) = @{$result};
            my $msg =
              isdual $code
              ? sprintf '%s (%d)', $code, $code
              : $code;

            log_exchange $exchange_id, "error: %s/%s: %s", $phase, $op, $msg;
        }
    }
}
