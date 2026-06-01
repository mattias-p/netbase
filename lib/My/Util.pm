package My::Util;

use Exporter     qw( import );
use Scalar::Util qw( blessed );

our @EXPORT_OK = qw(
  brief_event
  get_task_id
  log_exchange
);

sub get_task_id {
    my ( $socket_id, $query_id ) = @_;

    return ( $socket_id << 16 ) | $query_id;
}

sub log_exchange {
    my ( $exchange_id, $format, @args ) = @_;

    printf STDERR "%08x: $format\n", $exchange_id, @args;

    return;
}

sub brief_event {
    my ( $event ) = @_;
    if ( blessed $event && blessed $event eq 'Zonemaster::LDNS::Packet' ) {
        return $event->rcode;
    }
    else {
        my ( $_syscall, $errno ) = @{$event};
        return $errno;
    }
}

1;
