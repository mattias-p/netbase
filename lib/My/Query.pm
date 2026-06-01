package My::Query;
use v5.26;
use warnings;

use Zonemaster::LDNS::Packet;

sub new {
    my ( $class, $qname, $qtype ) = @_;

    $qname =~ s{([^.])$}{$1.};

    my $obj = {
        qname  => $qname,
        qtype  => $qtype,
        qclass => 'IN',
        rd     => 1,
    };

    return bless $obj, $class;
}

# Query matching according to RFC 5452
sub matches_question {
    my ( $self, $packet ) = @_;

    if ( ( my ( $question ) = $packet->question ) == 1 ) {
        return $self->matches( $question );
    }

    return;
}

sub matches {
    my ( $self, $rr ) = @_;

    return
         $rr->owner eq $self->{qname}
      && $rr->class eq $self->{qclass}
      && $rr->type eq $self->{qtype};
}

sub to_wire {
    my ( $self, $query_id ) = @_;

    my $packet = Zonemaster::LDNS::Packet->new( $self->{qname}, $self->{qtype}, 'IN' );

    $packet->id( $query_id );
    $packet->rd( $self->{rd} );

    return $packet->wireformat;
}

sub string {
    my ( $self ) = @_;

    my $rd =
      $self->{rd}
      ? "+rd"
      : "+nord";

    return sprintf "%s %s %s %s", $self->{qname}, $self->{qclass}, $self->{qtype}, $rd;
}

1;
