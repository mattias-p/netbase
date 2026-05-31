package My::Destination;
use v5.26;
use warnings;

sub new {
    my ( $class, $addr, $proto ) = @_;

    my $obj = {
        addr  => $addr,
        proto => $proto,
    };

    return bless $obj, $class;
}

sub addr {
    my ( $self ) = @_;

    return $self->{addr};
}

sub string {
    my ( $self ) = @_;

    return sprintf '%s/%s', $self->{addr}, $self->{proto};
}

1;
