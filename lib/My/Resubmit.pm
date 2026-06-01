package My::Resubmit;
use v5.26;
use warnings;

use Carp  qw( croak );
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
use My::Util     qw( log_exchange );
use Scalar::Util qw( blessed isdual );

sub new {
    my ( $class, $reactor, %params ) = @_;

    my $max_tries = delete $params{max_tries};

    if ( %params ) {
        croak "unrecognized params: " . join( ', ', sort keys %params );
    }

    $max_tries //= 3;

    my $obj = {
        inner     => $reactor,
        max_tries => $max_tries,
        exchanges => {},
        tries     => {},
    };

    return bless $obj, $class;
}

sub step {
    my ( $self ) = @_;

    return $self->{inner}->step;
}

sub next_result {
    my ( $self ) = @_;

    while ( my $result = $self->{inner}->next_result ) {
        if ( !defined $result ) {
            return;
        }

        my ( $exchange_id, $event ) = @{$result};
        if ( is_connection_error( $event ) ) {
            my $orig_id = $self->{exchanges}{$exchange_id};
            if ( ++$self->{tries}{$orig_id} < $self->{max_tries} ) {
                my $query = $self->{queries}{$orig_id};
                my $dest  = $self->{dests}{$orig_id};

                my $new_exchange_id = $self->{inner}->submit( $dest, $query );

                log_exchange $orig_id, "resubmitted as %08x", $new_exchange_id;

                delete $self->{exchanges}{$exchange_id};
                $self->{exchanges}{$new_exchange_id} = $orig_id;

                next;
            }
        }

        my $orig_id = delete $self->{exchanges}{$exchange_id}    #
          // croak sprintf "unregistered exchange %08x", $exchange_id;
        delete $self->{tries}{$orig_id};
        delete $self->{queries}{$orig_id};
        delete $self->{dests}{$orig_id};

        return [ $orig_id, $event ];
    }
}

sub submit {
    my ( $self, $dest, $query ) = @_;

    my $exchange_id = $self->{inner}->submit( $dest, $query );

    $self->{exchanges}{$exchange_id} = $exchange_id;
    $self->{queries}{$exchange_id}   = $query;
    $self->{dests}{$exchange_id}     = $dest;
    $self->{tries}{$exchange_id}     = 0;

    log_exchange $exchange_id, "registered";

    return $exchange_id;
}

sub new_socket_id {
    my ( $self ) = @_;

    return $self->{inner}->new_socket_id;
}

sub is_connection_error {
    my ( $event ) = @_;

    if ( blessed $event && blessed $event eq 'Zonemaster::LDNS::Packet' ) {
        return 0;
    }

    my ( $_op, $err ) = @{$event};

    return isdual( $err )
      ? ( $err eq ECONNABORTED
          || $err eq ECONNREFUSED
          || $err eq ECONNRESET
          || $err eq EHOSTUNREACH
          || $err eq ENETUNREACH
          || $err eq ENOTCONN
          || $err eq EPIPE
          || $err eq ETIMEDOUT )
      : (    $err eq 'TIMEOUT'
          || $err eq 'EOF' );
}

1;
