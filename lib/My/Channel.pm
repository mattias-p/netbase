package My::Channel;
use v5.26;
use warnings;

use Role::Tiny;

requires qw(
  is_accepting
  is_closed
  request
);

=head1 NAME

My::Channel - a role for channel implementations

=head1 DESCRIPTION

Every channel has responsibilities to accept requests, emit events, and report status.

Exactly one event must be emitted for each request. The event must be emitted within
bounded time after the request was made. How that upper bound is determined is up to the
channel implementation.

=head1 REQUIRED METHODS

=head2 is_accepting()

Check if the channel is accepting requests.

Once it returns false, it must never return true again.

=head2 is_closed()

Check if the channel is closed.

Once it returns true, it must never return false again.

A closed channel must neither accept requests nor emit events.

=head2 request( $query )

Request a DNS exchange.

Arguments:

=over 4

=item $query - a L<My::Query>. The query to send.

=back

Returns a task id for the task, or C<undef> if the instance is not accepting requests.

=cut

1;
