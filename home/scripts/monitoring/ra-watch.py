#!/usr/bin/env python3
"""ra-watch.py — who announces itself as an IPv6 router on this link?

Sends ONE Router Solicitation to all routers (ff02::2) and collects the Router
Advertisements that arrive during the next few seconds. It only looks: the appliance keeps
ignoring Router Advertisements (IPv6AcceptRA=no), so nothing it hears changes this host.

Why: on a home LAN any device can announce itself as an IPv6 router and as an IPv6 DNS
server, and phones and computers prefer IPv6 when it is offered. Most home switches cannot
filter that. The appliance can at least see it: every router must answer a solicitation
within half a second, whether it means well or not.

Usage:
  sudo ra-watch.py                 # one line per sender, then the summary
  sudo ra-watch.py --record        # the summary only (net-snapshot.sh calls it this way)
  sudo ra-watch.py --iface eth0 --listen 4
  sudo ra-watch.py --no-solicit    # listen only, send nothing
  ra-watch.py --selftest           # parse built-in sample packets (no root, no network)

Summary:  ra_src=N ra_def=N ra_dns=N
  ra_src  senders heard (a sender is one link-local source address)
  ra_def  senders that offer themselves as default router (router lifetime above 0)
  ra_dns  senders that announce an IPv6 DNS server (RDNSS option with a lifetime above 0)
  Every value is "na" when the tool could not listen (not root, no such interface).
The tool counts and lists; it does not judge. What is normal depends on the network: a
gateway without IPv6 service and this appliance with NETWORK_IPV6_LOCAL_PREFIX set both
announce with lifetime 0 and no DNS server, so ra_def=0 and ra_dns=0. A media box that is a
Thread border router is a third sender with lifetime 0. A value above 0 in ra_def or ra_dns
means some device now offers the LAN an IPv6 route or an IPv6 DNS server: find out which.

Limits: a sender that answers only chosen devices by unicast is not heard here, and
neither are DHCPv6 answers, which go to the device that asked. When the interface has no
IPv6 address (the default image: LinkLocalAddressing=no) no solicitation can be sent and
the tool only listens; routers that announce on their own every few minutes are then heard
only now and then. Packets a host would discard (hop limit below 255, a source that is not
link-local) are listed as "ignored" and not counted.

Exit: 0 listened (also when nothing was heard), 3 no permission, 4 other error.
Needs root: a raw ICMPv6 socket. Python standard library only.
"""
import argparse
import ipaddress
import select
import socket
import struct
import sys
import time

ICMPV6_FILTER = getattr(socket, 'ICMPV6_FILTER', 1)     # Linux value; Python does not name it
ND_ROUTER_SOLICIT, ND_ROUTER_ADVERT = 133, 134
ALL_ROUTERS = 'ff02::2'
PREFERENCE = {0: 'medium', 1: 'high', 2: 'reserved', 3: 'low'}


def lifetime(seconds):
    return 'infinite' if seconds == 0xFFFFFFFF else str(seconds)


def parse_ra(packet):
    """One Router Advertisement (ICMPv6 payload, type 134) as a dict, or None when malformed."""
    if len(packet) < 16 or packet[0] != ND_ROUTER_ADVERT or packet[1] != 0:
        return None
    hop, flags, router_lifetime = struct.unpack('!BBH', packet[4:8])
    ra = {'hop': hop, 'lifetime': router_lifetime,
          'flags': ''.join(c for c, bit in (('M', 0x80), ('O', 0x40)) if flags & bit) or '-',
          'pref': PREFERENCE[(flags >> 3) & 3], 'lladdr': '', 'mtu': '',
          'prefixes': [], 'routes': [], 'rdnss': [], 'dnssl': [], 'pref64': [], 'dns': False}
    pos = 16
    while pos + 2 <= len(packet):
        kind, units = packet[pos], packet[pos + 1]
        size = units * 8
        if units == 0 or pos + size > len(packet):
            return None                    # RFC 4861: an option of length 0 voids the packet
        body = packet[pos + 2:pos + size]
        if kind == 1 and size == 8:                                   # source link-layer address
            ra['lladdr'] = ':'.join(f'{b:02x}' for b in body)
        elif kind == 3 and size == 32:                                # prefix information
            plen, pflags, valid, preferred = struct.unpack('!BBII', body[:10])
            prefix = ipaddress.IPv6Address(body[14:30]).compressed
            marks = ''.join(c for c, bit in (('L', 0x80), ('A', 0x40)) if pflags & bit) or '-'
            ra['prefixes'].append(f'{prefix}/{plen}[{marks} valid={lifetime(valid)} '
                                  f'preferred={lifetime(preferred)}]')
        elif kind == 5 and size == 8:                                 # MTU
            ra['mtu'] = str(struct.unpack('!I', body[2:6])[0])
        elif kind == 24 and size in (8, 16, 24):                      # route information
            plen, rflags, valid = struct.unpack('!BBI', body[:6])
            prefix = ipaddress.IPv6Address(body[6:].ljust(16, b'\0')).compressed
            ra['routes'].append(f'{prefix}/{plen}[{PREFERENCE[(rflags >> 3) & 3]} '
                                f'lifetime={lifetime(valid)}]')
        elif kind == 25 and size >= 24 and (size - 8) % 16 == 0:      # recursive DNS servers
            valid = struct.unpack('!I', body[2:6])[0]
            servers = [ipaddress.IPv6Address(body[i:i + 16]).compressed
                       for i in range(6, len(body), 16)]
            ra['rdnss'].append(f"{','.join(servers)}[lifetime={lifetime(valid)}]")
            ra['dns'] = ra['dns'] or valid > 0
        elif kind == 31 and size >= 16:                               # DNS search list
            valid = struct.unpack('!I', body[2:6])[0]
            ra['dnssl'].append(f"{','.join(domain_names(body[6:])) or '?'}"
                               f'[lifetime={lifetime(valid)}]')
        elif kind == 38 and size == 16:                               # NAT64 prefix (PREF64)
            scaled = struct.unpack('!H', body[:2])[0]
            plen = (96, 64, 56, 48, 40, 32, 0, 0)[scaled & 7]
            prefix = ipaddress.IPv6Address(body[2:14] + b'\0\0\0\0').compressed
            ra['pref64'].append(f'{prefix}/{plen}[lifetime={scaled & 0xFFF8}]')
        pos += size
    return ra


def domain_names(data):
    """The names of a DNS search list option (RFC 1035 labels, no compression)."""
    names, labels, pos = [], [], 0
    while pos < len(data):
        n = data[pos]
        pos += 1
        if n == 0:
            if labels:
                names.append('.'.join(labels))
            labels = []
        elif n > 63 or pos + n > len(data):
            break
        else:
            labels.append(''.join(chr(c) if 33 <= c < 127 else '?' for c in data[pos:pos + n]))
            pos += n
    return names


def describe(source, ra, own):
    parts = [f'ra sender={source}', f"lifetime={ra['lifetime']}", f"flags={ra['flags']}",
             f"pref={ra['pref']}", f"hop={ra['hop']}"]
    for key in ('lladdr', 'mtu'):
        if ra[key]:
            parts.append(f'{key}={ra[key]}')
    for key, label in (('prefixes', 'prefix'), ('routes', 'route'), ('rdnss', 'rdnss'),
                       ('dnssl', 'dnssl'), ('pref64', 'pref64')):
        parts += [f'{label}={item}' for item in ra[key]]
    if source in own:
        parts.append('(this host)')
    return ' '.join(parts)


def summary(senders):
    if senders is None:
        return 'ra_src=na ra_def=na ra_dns=na'
    return (f'ra_src={len(senders)} '
            f"ra_def={sum(ra['lifetime'] > 0 for ra in senders.values())} "
            f"ra_dns={sum(ra['dns'] for ra in senders.values())}")


def merge(old, new):
    """A sender may answer twice (solicited and periodic): keep the larger claim of each."""
    if old is None:
        return new
    old['lifetime'] = max(old['lifetime'], new['lifetime'])
    old['dns'] = old['dns'] or new['dns']
    for key in ('prefixes', 'routes', 'rdnss', 'dnssl', 'pref64'):
        old[key] += [item for item in new[key] if item not in old[key]]
    for key in ('lladdr', 'mtu'):
        old[key] = old[key] or new[key]
    return old


def own_addresses(iface):
    """This host's IPv6 addresses on the interface, from /proc/net/if_inet6."""
    own = set()
    try:
        with open('/proc/net/if_inet6') as f:
            for line in f:
                fields = line.split()
                if len(fields) == 6 and fields[5] == iface:
                    own.add(ipaddress.IPv6Address(bytes.fromhex(fields[0])).compressed)
    except OSError:
        pass
    return own


def listen(iface, seconds, solicit):
    """Return (senders, notes): senders maps a source address to its merged advertisement."""
    index = socket.if_nametoindex(iface)
    notes = []
    with socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, iface.encode() + b'\0')
        # Linux ICMPv6 filter: a set bit BLOCKS that type. Pass Router Advertisements only.
        block = [0xFFFFFFFF] * 8
        block[ND_ROUTER_ADVERT >> 5] &= ~(1 << (ND_ROUTER_ADVERT & 31))
        try:
            sock.setsockopt(socket.IPPROTO_ICMPV6, ICMPV6_FILTER, struct.pack('@8I', *block))
        except OSError:
            pass                                   # the type is checked again below
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_RECVHOPLIMIT, 1)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, index)
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_LOOP, 1)
        if solicit:
            # type, code, checksum (the kernel fills it in for ICMPv6 raw sockets), reserved.
            # No source link-layer option: it is optional, and forbidden without an address.
            try:
                sock.sendto(struct.pack('!BBHI', ND_ROUTER_SOLICIT, 0, 0, 0),
                            (ALL_ROUTERS, 0, 0, index))
            except OSError as e:
                notes.append(f'ra note: no solicitation sent ({e.strerror}); listening only')
        else:
            notes.append('ra note: listening only (--no-solicit)')
        senders, ignored = {}, 0
        deadline = time.monotonic() + seconds
        while (left := deadline - time.monotonic()) > 0:
            if not select.select([sock], [], [], left)[0]:
                break
            packet, ancillary, _, address = sock.recvmsg(2048, 64)
            hop = next((struct.unpack('@i', data[:4])[0] for level, kind, data in ancillary
                        if level == socket.IPPROTO_IPV6 and kind == socket.IPV6_HOPLIMIT), 255)
            source = ipaddress.IPv6Address(address[0].split('%')[0])
            if packet[:1] != bytes([ND_ROUTER_ADVERT]):
                continue
            ra = parse_ra(packet)
            if ra is None or hop != 255 or not source.is_link_local:
                ignored += 1               # a host discards these too (RFC 4861, 6.1.2)
                continue
            senders[source.compressed] = merge(senders.get(source.compressed), ra)
        if ignored:
            notes.append(f'ra note: {ignored} advertisement(s) ignored as invalid')
    return senders, notes


# Sample packets for --selftest: ICMPv6 payloads as a router would send them.
def _sample(router_lifetime, flags=0, options=b''):
    return struct.pack('!BBHBBHII', ND_ROUTER_ADVERT, 0, 0, 64, flags, router_lifetime, 0, 0) + options


def _prefix(prefix, plen=64, flags=0xC0, valid=86400, preferred=14400):
    return struct.pack('!BBBBIII', 3, 4, plen, flags, valid, preferred, 0) + ipaddress.IPv6Address(prefix).packed


def _rdnss(valid, *servers):
    return (struct.pack('!BBHI', 25, 1 + 2 * len(servers), 0, valid)
            + b''.join(ipaddress.IPv6Address(s).packed for s in servers))


def selftest():
    lla = bytes([1, 1, 0x02, 0, 0x5E, 0x10, 0, 1])
    cases = [
        ('quiet gateway: lifetime 0, prefix ::/64',
         _sample(0, options=lla + _prefix('::')), (0, False, 1)),
        ('local-prefix announcer: lifetime 0, unique local prefix',
         _sample(0, options=_prefix('fd12:3456:789a:1::')), (0, False, 1)),
        ('default router with DNS: lifetime 1800, RDNSS',
         _sample(1800, 0x40, lla + _prefix('2001:db8:1::') + _rdnss(600, '2001:db8:1::53')
                 + struct.pack('!BBHI', 5, 1, 0, 1500)), (1800, True, 1)),
        ('withdrawn DNS server: RDNSS with lifetime 0',
         _sample(0, options=_rdnss(0, '2001:db8::53')), (0, False, 0)),
        ('two prefixes, a route and a search list',
         _sample(0, options=_prefix('fd00:1::') + _prefix('fd00:2::')
                 + struct.pack('!BBBBI', 24, 2, 64, 0x08, 1800) + ipaddress.IPv6Address('fd00:3::').packed[:8]
                 + struct.pack('!BBHI', 31, 2, 0, 600) + b'\x03lan\x00' + b'\0' * 3), (0, False, 2)),
    ]
    bad = [('too short', _sample(0)[:12]), ('option of length 0', _sample(0, options=b'\x03\x00' + b'\0' * 6)),
           ('option runs past the end', _sample(0, options=b'\x03\x04' + b'\0' * 6)),
           ('not an advertisement', bytes([ND_ROUTER_SOLICIT]) + _sample(0)[1:])]
    failures = 0
    for name, packet, (want_life, want_dns, want_prefixes) in cases:
        ra = parse_ra(packet)
        ok = (ra is not None and ra['lifetime'] == want_life and ra['dns'] == want_dns
              and len(ra['prefixes']) == want_prefixes)
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}")
        if ra:
            print('     ' + describe('fe80::1', ra, set()))
    for name, packet in bad:
        ok = parse_ra(packet) is None
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} refused: {name}")
    senders = {'fe80::1': parse_ra(cases[0][1]), 'fe80::2': parse_ra(cases[2][1])}
    senders['fe80::1'] = merge(senders['fe80::1'], parse_ra(cases[1][1]))
    line = summary(senders)
    ok = line == 'ra_src=2 ra_def=1 ra_dns=1' and summary(None) == 'ra_src=na ra_def=na ra_dns=na'
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} summary: {line}")
    return 1 if failures else 0


def main():
    ap = argparse.ArgumentParser(description='List the IPv6 routers that announce themselves on this link.')
    ap.add_argument('--iface', help='interface (default: the one with the IPv4 default route)')
    ap.add_argument('--listen', type=float, default=4.0, metavar='SECONDS',
                    help='how long to collect advertisements (default 4)')
    ap.add_argument('--no-solicit', action='store_true', help='listen only, send nothing')
    ap.add_argument('--record', action='store_true', help='print the summary line only')
    ap.add_argument('--selftest', action='store_true', help='parse built-in sample packets and exit')
    a = ap.parse_args()
    if a.selftest:
        return selftest()
    if not 0.5 <= a.listen <= 60:
        ap.error('--listen takes 0.5 to 60 seconds')
    iface = a.iface or default_interface()
    code, senders, lines = 0, None, []
    try:
        if not iface:
            raise OSError('no interface given and no IPv4 default route to take it from')
        senders, lines = listen(iface, a.listen, not a.no_solicit)
        own = own_addresses(iface)
        lines += [describe(source, ra, own) for source, ra in sorted(senders.items())]
    except PermissionError:
        print('ra-watch.py: needs root (a raw ICMPv6 socket)', file=sys.stderr)
        code = 3
    except OSError as e:
        print(f'ra-watch.py: {e.strerror or e}', file=sys.stderr)
        code = 4
    if not a.record:
        for line in lines:
            print(line)
    print(summary(senders))
    return code


def default_interface():
    try:
        with open('/proc/net/route') as f:
            for line in f.readlines()[1:]:
                fields = line.split()
                if len(fields) > 2 and fields[1] == '00000000':
                    return fields[0]
    except OSError:
        pass
    return ''


if __name__ == '__main__':
    sys.exit(main())
