package My::Query;
use v5.26;
use warnings;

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

1;
