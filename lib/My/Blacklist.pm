package My::Blacklist;
use v5.26;
use warnings;

use Errno qw(
  ECONNABORTED
  ECONNREFUSED
  ECONNRESET
  EHOSTUNREACH
  ENETUNREACH
  ENOTCONN
  EPIPE
  ETIMEDOUT
);
use Scalar::Util qw( blessed isdual );

sub new {
    my ( $class, $reactor, %params ) = @_;

    my $obj = {
        inner     => $reactor,
        events    => {},
        dest_ids  => {},
        results   => [],
        socket_id => $reactor->new_socket_id,
        query_id  => 0,
    };

    return bless $obj, $class;
}

sub step {
    my ( $self ) = @_;

    return $self->{inner}->step || @{ $self->{results} } > 0;
}

sub next_result {
    my ( $self ) = @_;

    if ( my $result = shift @{ $self->{results} } ) {
        return $result;
    }

    while ( my $result = $self->{inner}->next_result ) {
        if ( !defined $result ) {
            return;
        }

        my ( $exchange_id, $event ) = @{$result};
        if ( is_destination_error( $event ) ) {
            my $dest_id = $self->{dest_ids}{$exchange_id};
            $self->{events}{$dest_id} = $event;
        }

        return $result;
    }
}

sub submit {
    my ( $self, $dest, $query ) = @_;

    if ( my $event = $self->{events}{ $dest->string } ) {
        my $exchange_id = 65536 * $self->{socket_id} + ++$self->{query_id};
        push @{ $self->{results} }, [ $exchange_id, $event ];
        return $exchange_id;
    }

    my $exchange_id = $self->{inner}->submit( $dest, $query );

    $self->{dest_ids}{$exchange_id} = $dest->string;

    return $exchange_id;
}

sub new_socket_id {
    my ( $self ) = @_;

    return $self->{inner}->new_socket_id;
}

sub is_destination_error {
    my ( $event ) = @_;

    if ( blessed $event && blessed $event eq 'Zonemaster::LDNS::Packet' ) {
        return 0;
    }

    my ( $_op, $err ) = @{$event};

    return isdual( $err )
      && ( $err eq ECONNABORTED
        || $err eq ECONNREFUSED );
}

1;
