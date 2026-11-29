import ContainerResource

enum GuestContainerdRelay {
    static func configuration() -> ProcessConfiguration {
        ProcessConfiguration(
            executable: "/usr/bin/perl",
            arguments: ["-e", program, "--", "/run/user/1000/docker/containerd/containerd.sock"],
            environment: [],
            user: .id(uid: 1000, gid: 1000)
        )
    }

    // The shipped guest already includes these Perl core modules. This also supports existing profile disks.
    private static let program = #"""
    use strict;
    use warnings;
    use Errno qw(EAGAIN EWOULDBLOCK EINTR);
    use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
    use IO::Select;
    use IO::Socket::UNIX;
    use Socket qw(SOCK_STREAM SHUT_WR);

    my $upstream = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $ARGV[0])
        or die "Cannot connect to containerd: $!\n";
    $SIG{PIPE} = 'IGNORE';
    for my $stream (\*STDIN, \*STDOUT, $upstream) {
        my $flags = fcntl($stream, F_GETFL, 0);
        defined($flags) && defined(fcntl($stream, F_SETFL, $flags | O_NONBLOCK))
            or die "Cannot configure relay descriptor: $!\n";
    }

    # Each direction has at most one pending chunk, so a blocked reader cannot grow the bridge's memory.
    my @paths = (
        { source => \*STDIN, target => $upstream, buffer => '', closed => 0 },
        { source => $upstream, target => \*STDOUT, buffer => '', closed => 0 },
    );
    sub retryable { return $! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK; }
    while (!$paths[0]{closed} || !$paths[1]{closed}) {
        my $readers = IO::Select->new();
        my $writers = IO::Select->new();
        for my $path (@paths) {
            next if $path->{closed};
            if (length($path->{buffer})) { $writers->add($path->{target}); }
            else { $readers->add($path->{source}); }
        }
        my ($readable, $writable) = IO::Select->select($readers, $writers, undef);
        next if !defined($readable) && $! == EINTR;
        defined($readable) or die "Cannot poll relay descriptors: $!\n";
        my %can_read = map { fileno($_) => 1 } @$readable;
        my %can_write = map { fileno($_) => 1 } @$writable;
        for my $path (@paths) {
            next if $path->{closed};
            if (length($path->{buffer})) {
                next unless $can_write{fileno($path->{target})};
                my $count = syswrite($path->{target}, $path->{buffer});
                next if !defined($count) && retryable();
                defined($count) && $count > 0 or die "Cannot write relay data: $!\n";
                substr($path->{buffer}, 0, $count, '');
            } elsif ($can_read{fileno($path->{source})}) {
                my $count = sysread($path->{source}, $path->{buffer}, 65536);
                next if !defined($count) && retryable();
                defined($count) or die "Cannot read relay data: $!\n";
                if ($count == 0) {
                    $path->{closed} = 1;
                    if ($path == $paths[0]) { shutdown($upstream, SHUT_WR); }
                    else { close(STDOUT); }
                }
            }
        }
    }
    """#
}
