#!/usr/bin/env bash
# SmartDNS Release48.4 configuration compiler and isolated DNS probes.
# Source-only library: no system DNS or service changes on import.
# References: pymumu.github.io/smartdns/config/{domain-forwarding,bootstrap-dns}/
# Official list: github.com/1-stream/1stream-public-utils/stream.smartdns.list

sd_config_python() {
    python3 - "$@" <<'PY'
import contextlib
import hashlib
import http.client
import io
import ipaddress
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time


class ConfigError(Exception):
    pass


def host_ok(value):
    if not isinstance(value, str) or len(value) > 253 or not value.isascii():
        return False
    parts = value.split('.')
    if len(parts) < 2 or not any(c.isalpha() for c in parts[-1]):
        return False
    return all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', p) for p in parts)


def rule_domain_ok(value):
    # The current official list includes the .bbc top-level domain.
    return host_ok(value) or bool(re.fullmatch(r'[A-Za-z][A-Za-z0-9-]{0,61}[A-Za-z0-9]|[A-Za-z]', value))


def read_text(path, limit=2_000_000, optional=False):
    path = Path(path)
    if optional and not path.exists():
        return ''
    if path.is_symlink() or not path.is_file() or path.stat().st_size > limit:
        raise ConfigError('配置文件不存在、类型不正确或超过大小限制')
    try:
        value = path.read_text(encoding='utf-8')
    except UnicodeError:
        raise ConfigError('配置必须为 UTF-8 文本') from None
    if '\x00' in value or '\ufeff' in value:
        raise ConfigError('配置含有不支持的控制字符或 BOM')
    return value


def rules_parse(path, custom=False):
    rules = {}
    text = read_text(path, optional=custom)
    for number, line in enumerate(text.splitlines(), 1):
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        pattern = r'nameserver\s+/([^/]+)/' + (r'(normal|onestream)' if custom else r'(<replace with groupname>)')
        match = re.fullmatch(pattern, line)
        if not match or not rule_domain_ok(match[1]):
            kind = '自定义' if custom else '官方'
            raise ConfigError(f'{kind}规则第 {number} 行格式不支持（仅允许域名 nameserver 规则）')
        domain = match[1].lower()
        if custom and domain in rules:
            raise ConfigError(f'自定义规则第 {number} 行重复定义同一域名')
        rules[domain] = match[2] if custom else 'onestream'
    if not custom and not rules:
        raise ConfigError('官方规则为空或没有可用分流项')
    if len(rules) > 10000:
        raise ConfigError('规则数量超过安全限制')
    return rules


def load_bundle(directory, mode):
    if mode not in ('normal', '1stream'):
        raise ConfigError('DNS 模式不正确')
    directory = Path(directory)
    upstreams = []
    for line in read_text(directory / 'upstreams', limit=8192).splitlines():
        try:
            address = ipaddress.ip_address(line)
            if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
                address = address.ipv4_mapped
        except ValueError:
            raise ConfigError('原 DNS 上游列表含无效地址') from None
        if address.is_loopback or address.is_unspecified or address.is_multicast or '%' in line:
            raise ConfigError('原 DNS 上游不能是本机、未指定、多播或带作用域的地址')
        if str(address) not in upstreams:
            upstreams.append(str(address))
    if not upstreams or len(upstreams) > 16:
        raise ConfigError('原 DNS 上游数量必须为 1 至 16')
    bundle = {'upstreams': upstreams, 'mode': mode, 'rules': {}, 'custom': {}, 'host': ''}
    # Emergency normal mode never reads/loads a provider hostname or provider rules.
    if mode == 'normal':
        return bundle
    host = read_text(directory / 'host', limit=1024).strip()
    if not host_ok(host):
        raise ConfigError('1stream 接入地址格式无效；只输入面板主机名')
    official = rules_parse(directory / 'official.list')
    custom = rules_parse(directory / 'custom.conf', custom=True)
    # Compile one unique entry per domain; precedence is explicit, not file order.
    rules = dict(official)
    rules.update(custom)
    if custom.get(host.lower()) == 'onestream':
        raise ConfigError('自定义规则不能把受管接入主机转回 1stream，以免引导解析循环')
    # Release48.4 -bootstrap-dns also excludes that server from the default group.
    # Retain normal upstreams in default; pin the provider hostname to their group.
    rules[host.lower()] = 'normal'
    if not any(group == 'onestream' for group in rules.values()):
        raise ConfigError('1stream 配置没有任何有效分流域名')
    bundle.update(host=host, rules=rules, custom=custom)
    return bundle


def selected_group(rules, domain):
    parts = domain.lower().split('.')
    for offset in range(len(parts)):
        group = rules.get('.'.join(parts[offset:]))
        if group:
            return group
    return 'normal'


def compile_config(bundle, port, replacements=None):
    if not 1 <= int(port) <= 65535:
        raise ConfigError('本机监听端口无效')
    lines = [
        '# Managed by vps-scripts SmartDNS manager v1',
        '# mode: ' + bundle['mode'],
        'server-name vps-smartdns-manager',
        f'bind 127.0.0.1:{port}',
        f'bind-tcp 127.0.0.1:{port}',
        'cache-size 0', 'cache-persist no', 'prefetch-domain no', 'serve-expired no',
        # Release48.4 creates these directories even with logging/cache disabled.
        'data-dir /run/vps-smartdns-manager',
        'log-file /run/vps-smartdns-manager/smartdns.log',
        'cache-file /run/vps-smartdns-manager/smartdns.cache',
        'speed-check-mode none', 'dualstack-ip-selection no',
        'resolv-hostname no', 'mdns-lookup no',
        'log-level off', 'log-console no', 'log-syslog no', 'audit-enable no',
    ]
    if replacements:
        lines.append(f'server 127.0.0.1:{replacements["normal"]} -group normal')
    else:
        for address in bundle['upstreams']:
            endpoint = f'[{address}]' if ':' in address else address
            lines.append(f'server {endpoint} -group normal')
    if bundle['mode'] == '1stream':
        if replacements:
            lines.append(f'server 127.0.0.1:{replacements["onestream"]} -group onestream -exclude-default-group')
        else:
            # Supported platforms use Debian/Ubuntu's maintained trust bundle.
            lines.append('ca-file /etc/ssl/certs/ca-certificates.crt')
            lines.append(f'server-https https://{bundle["host"]}/dns-query -group onestream -exclude-default-group')
        lines.extend(f'nameserver /{domain}/{group}' for domain, group in sorted(bundle['rules'].items()))
    return '\n'.join(lines) + '\n'


def dns_name(packet, offset):
    labels, seen, end = [], set(), None
    while True:
        if offset in seen or offset >= len(packet):
            raise ConfigError('DNS 响应名称编码无效')
        seen.add(offset)
        size = packet[offset]
        if size & 0xc0 == 0xc0:
            if offset + 1 >= len(packet):
                raise ConfigError('DNS 响应名称截断')
            if end is None:
                end = offset + 2
            offset = ((size & 0x3f) << 8) | packet[offset + 1]
            continue
        if size > 63:
            raise ConfigError('DNS 响应标签无效')
        offset += 1
        if not size:
            return '.'.join(labels).lower(), (end if end is not None else offset)
        if offset + size > len(packet):
            raise ConfigError('DNS 响应标签截断')
        try:
            labels.append(packet[offset:offset + size].decode('ascii'))
        except UnicodeError:
            raise ConfigError('DNS 响应标签不是 ASCII') from None
        offset += size


def make_query(domain, qtype=1):
    if not rule_domain_ok(domain):
        raise ConfigError('DNS 测试域名无效')
    qname = b''.join(bytes([len(label)]) + label.encode('ascii') for label in domain.split('.')) + b'\0'
    return struct.pack('!HHHHHH', secrets.randbits(16), 0x0100, 1, 0, 0, 0) + qname + struct.pack('!HH', qtype, 1)


def parse_response(packet, query):
    if len(packet) < 12 or len(packet) > 65535:
        raise ConfigError('DNS 响应长度错误')
    ident, flags, qd, an, ns, ar = struct.unpack('!6H', packet[:12])
    expected = struct.unpack('!H', query[:2])[0]
    if ident != expected or not flags & 0x8000 or flags & 0x7800 or qd != 1:
        raise ConfigError('DNS 响应标识、方向或问题数量不匹配')
    name, end = dns_name(packet, 12)
    qname, qend = dns_name(query, 12)
    if end + 4 > len(packet) or name != qname or packet[end:end + 4] != query[qend:qend + 4]:
        raise ConfigError('DNS 响应问题不匹配')
    rcode = flags & 15
    if rcode not in (0, 3):
        raise ConfigError(f'DNS 返回失败状态 RCODE={rcode}')
    offset, addresses = end + 4, []
    for number in range(an + ns + ar):
        _, offset = dns_name(packet, offset)
        if offset + 10 > len(packet):
            raise ConfigError('DNS 资源记录截断')
        kind, klass, _, size = struct.unpack('!HHIH', packet[offset:offset + 10])
        offset += 10
        if offset + size > len(packet):
            raise ConfigError('DNS 记录正文截断')
        if number < an and klass == 1 and ((kind == 1 and size == 4) or (kind == 28 and size == 16)):
            addresses.append(str(ipaddress.ip_address(packet[offset:offset + size])))
        offset += size
    if offset != len(packet):
        raise ConfigError('DNS 响应含未解析尾部')
    return {'rcode': rcode, 'answers': addresses, 'truncated': bool(flags & 0x0200), 'answer_count': an}


def remaining_time(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('DNS operation deadline exceeded')
    return remaining


def receive_exact(connection, length, deadline=None):
    result = b''
    while len(result) < length:
        if deadline is not None:
            connection.settimeout(remaining_time(deadline))
        block = connection.recv(length - len(result))
        if not block:
            raise ConfigError('DNS TCP 响应提前关闭')
        result += block
    return result


def dns_query(address, port, domain, tcp=False, qtype=1, timeout=4, deadline=None):
    deadline = min(deadline, time.monotonic() + timeout) if deadline is not None else time.monotonic() + timeout
    query = make_query(domain, qtype)
    family = socket.AF_INET6 if ':' in address else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as connection:
        connection.settimeout(remaining_time(deadline))
        connection.connect((address, int(port)))
        connection.settimeout(remaining_time(deadline))
        if tcp:
            connection.sendall(struct.pack('!H', len(query)) + query)
            size = struct.unpack('!H', receive_exact(connection, 2, deadline))[0]
            packet = receive_exact(connection, size, deadline)
        else:
            connection.send(query)
            connection.settimeout(remaining_time(deadline))
            packet = connection.recv(65536)
    # A truncated UDP message is intentionally incomplete; retry it before full parsing.
    if not tcp and len(packet) >= 4 and packet[:2] == query[:2] and packet[2] & 2:
        return dns_query(address, port, domain, tcp=True, qtype=qtype, timeout=timeout, deadline=deadline)
    result = parse_response(packet, query)
    if result['truncated']:
        raise ConfigError('DNS TCP 响应仍被截断')
    return result


def test_domains(bundle):
    normal = next((d for d in ('example.com', 'www.iana.org', 'example.net', 'example.org')
                   if selected_group(bundle['rules'], d) == 'normal'), None)
    if normal is None:
        raise ConfigError('常规诊断域名全部被分流；请至少保留一个普通模式诊断域名')
    split = next((d for d, group in sorted(bundle['rules'].items()) if group == 'onestream'), None)
    return normal, split


class DoHTimeout(TimeoutError):
    pass


class DoHDeadline:
    """One budget for bootstrap and every HTTPS attempt, including trickle reads."""
    def __init__(self, seconds):
        self.end = time.monotonic() + seconds
        self._finished = threading.Event()
        self._guard = threading.Lock()
        self._socket = None
        self._expired = False
        self._thread = threading.Thread(target=self._expire, name='vps-smartdns-doh-deadline', daemon=True)

    def remaining(self):
        value = self.end - time.monotonic()
        if self._expired or value <= 0:
            raise DoHTimeout()
        return value

    def track(self, connection):
        with self._guard:
            self.remaining()
            self._socket = connection

    def release(self, connection):
        with self._guard:
            if self._socket is connection:
                self._socket = None

    def _expire(self):
        if self._finished.wait(max(0, self.end - time.monotonic())):
            return
        with self._guard:
            self._expired = True
            if self._socket is not None:
                # HTTPResponse may own a makefile after HTTPConnection.sock becomes
                # None. Retain the actual socket until the response is closed so a
                # slow status/header/body read can always be interrupted.
                try:
                    self._socket.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_):
        self._finished.set()
        self._thread.join()


def bootstrap(bundle, budget):
    addresses = []
    for upstream in bundle['upstreams']:
        for qtype in (1, 28):
            budget.remaining()
            try:
                reply = dns_query(upstream, 53, bundle['host'], qtype=qtype, deadline=budget.end)
                for value in reply['answers']:
                    address = ipaddress.ip_address(value)
                    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
                        address = address.ipv4_mapped
                        value = str(address)
                    if not (address.is_loopback or address.is_unspecified or address.is_multicast):
                        if value not in addresses:
                            addresses.append(value)
            except (OSError, ConfigError):
                budget.remaining()
                continue
        if addresses:
            break
    budget.remaining()
    if not addresses:
        raise ConfigError('接入引导 DNS 失败：原上游没有返回可用地址；未使用系统本机入口或公共备用 DNS')
    return addresses


class PinnedHTTPS(http.client.HTTPSConnection):
    def __init__(self, hostname, address, budget):
        super().__init__(hostname, 443, timeout=min(7, budget.remaining()),
                         context=ssl.create_default_context())
        self.address = address
        self.budget = budget
        self.deadline_socket = None

    def _track(self, connection):
        self.deadline_socket = connection
        self.budget.track(connection)

    def _timeout(self):
        return min(7, self.budget.remaining())

    def connect(self):
        # The bootstrap result is an IP literal; never let this connection invoke
        # another hostname resolver outside the common budget.
        family = socket.AF_INET6 if ipaddress.ip_address(self.address).version == 6 else socket.AF_INET
        raw = socket.socket(family, socket.SOCK_STREAM)
        try:
            self._track(raw)
            raw.settimeout(self._timeout())
            raw.connect((self.address, self.port))
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host, do_handshake_on_connect=False)
            self._track(self.sock)
            self.sock.settimeout(self._timeout())
            self.sock.do_handshake()
            self.sock.settimeout(self._timeout())
        except BaseException:
            if self.sock is not None:
                self.sock.close()
            raw.close()
            raise


def doh_test(bundle, timeout=30):
    try:
        with DoHDeadline(timeout) as budget:
            addresses = bootstrap(bundle, budget)
            budget.remaining()
            print('接入主机引导解析通过（使用原普通上游）。', flush=True)
            _, domain = test_domains(bundle)
            query = make_query(domain)
            last = '连接失败'
            for address in addresses[:6]:
                budget.remaining()
                connection = PinnedHTTPS(bundle['host'], address, budget)
                response = None
                try:
                    connection.request('POST', '/dns-query', body=query, headers={
                        'Accept': 'application/dns-message', 'Content-Type': 'application/dns-message'})
                    response = connection.getresponse()
                    budget.remaining()
                    if response.status != 200:
                        last = f'HTTP 状态 {response.status}'
                        continue
                    if response.getheader('Content-Type', '').split(';')[0].strip().lower() != 'application/dns-message':
                        last = '响应类型不是 DNS 报文'
                        continue
                    packet = response.read(65536)
                    budget.remaining()
                    reply = parse_response(packet, query)
                    if reply['truncated']:
                        last = 'DoH DNS 报文被截断'
                        continue
                    label = '有地址记录' if reply['answers'] else ('合法 NXDOMAIN' if reply['rcode'] == 3 else '合法空记录')
                    print(f'DNS 接入测试通过：TLS 证书验证通过，真实 DoH DNS 应答（{label}）。', flush=True)
                    return
                except DoHTimeout:
                    raise
                except ssl.SSLCertVerificationError:
                    last = 'TLS 证书或主机名校验失败'
                except ssl.SSLError:
                    last = 'TLS 握手失败'
                except ConfigError as error:
                    last = str(error)
                except (OSError, http.client.HTTPException):
                    last = 'DoH 连接失败或超时'
                finally:
                    if response is not None:
                        response.close()
                    connection.close()
                    budget.release(getattr(connection, 'deadline_socket', None))
                budget.remaining()
            budget.remaining()
            raise ConfigError('DNS 接入测试失败：' + last + '（接入地址已遮蔽）')
    except DoHTimeout:
        raise ConfigError(f'DNS 接入测试超过 {timeout:g} 秒整体期限（接入地址已遮蔽）') from None


def probe_local(port, bundle, deadline=None):
    normal, split = test_domains(bundle)
    for transport in (False, True):
        result = dns_query('127.0.0.1', port, normal, tcp=transport, timeout=6, deadline=deadline)
        if not result['answers']:
            raise ConfigError('本机普通 DNS 诊断返回空记录，不能确认系统解析可用')
    print('本机普通 DNS UDP/TCP 解析通过。', flush=True)
    if split:
        states = []
        for transport in (False, True):
            result = dns_query('127.0.0.1', port, split, tcp=transport, timeout=8, deadline=deadline)
            states.append('地址记录' if result['answers'] else ('NXDOMAIN' if result['rcode'] == 3 else '空记录'))
        print('本机分流域名 UDP/TCP DNS 应答通过（' + '/'.join(states) + '；不代表解锁）。', flush=True)


def wait_probe_local(port, bundle, process=None, timeout=40):
    # TCP listening is not sufficient: a hostname-based DoH server is added asynchronously.
    deadline = time.monotonic() + timeout
    last = 'DNS 查询未完成'
    while time.monotonic() < deadline:
        if process is not None and process.poll() is not None:
            raise ConfigError('候选测试实例已退出，DNS 就绪验证失败')
        output = io.StringIO()
        try:
            with contextlib.redirect_stdout(output):
                probe_local(port, bundle, deadline=deadline)
            print(output.getvalue(), end='', flush=True)
            return
        except ConfigError as error:
            last = str(error)
        except OSError:
            last = 'DNS 连接失败或超时'
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(.5, remaining))
    raise ConfigError(f'本机 DNS 就绪验证在 {timeout} 秒内未通过：{last}；未修改现行配置')


def choose_port():
    # Both transports must be free. A racing bind later is treated as a failed test.
    for _ in range(30):
        with socket.socket() as tcp:
            tcp.bind(('127.0.0.1', 0))
            port = tcp.getsockname()[1]
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
                    udp.bind(('127.0.0.1', port))
                    return port
            except OSError:
                pass
    raise ConfigError('无法分配临时回环测试端口')


@contextlib.contextmanager
def instance(binary, config, directory, port):
    conf = Path(directory) / 'test.conf'
    # Relative paths are resolved against the configuration file by Release48.4
    # conf_get_conf_fullpath(), including when the private directory contains spaces.
    # Remove old directives before adding one of each; never depend on duplicate precedence.
    private_paths = {'data-dir': 'data', 'log-file': 'smartdns.log', 'cache-file': 'smartdns.cache'}
    lines = [line for line in config.splitlines()
             if not line.strip() or line.split(None, 1)[0] not in private_paths]
    lines.extend(f'{key} {value}' for key, value in private_paths.items())
    conf.write_text('\n'.join(lines) + '\n', encoding='utf-8')
    conf.chmod(0o600)
    proc = None
    try:
        # -f/-c/-p are real Release48.4 options; no imaginary syntax-check flag.
        proc = subprocess.Popen([binary, '-f', '-c', str(conf), '-p', str(Path(directory) / 'test.pid')],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                cwd=directory, start_new_session=True)
        ready = False
        for _ in range(40):
            if proc.poll() is not None:
                break
            try:
                with socket.create_connection(('127.0.0.1', port), timeout=.15):
                    ready = True
                    break
            except OSError:
                time.sleep(.1)
        if not ready or proc.poll() is not None:
            raise ConfigError('候选配置加载失败或临时端口冲突；未修改现行服务')
        yield proc
        if proc.poll() is not None:
            raise ConfigError('候选测试实例异常退出')
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)


class MarkerServer(socketserver.ThreadingUDPServer):
    daemon_threads = True


class MarkerHandler(socketserver.BaseRequestHandler):
    def handle(self):
        packet, connection = self.request
        try:
            name, end = dns_name(packet, 12)
            if end + 4 > len(packet):
                return
            kind, klass = struct.unpack('!HH', packet[end:end + 4])
            with self.server.guard:
                self.server.queries.append(name)
            answer = b''
            if kind == 1 and klass == 1:
                answer = b'\xc0\x0c' + struct.pack('!HHIH', 1, 1, 1, 4) + socket.inet_aton(self.server.marker)
            reply = packet[:2] + struct.pack('!5H', 0x8180, 1, int(bool(answer)), 0, 0) + packet[12:end + 4] + answer
            connection.sendto(reply, self.client_address)
        except (OSError, ConfigError, struct.error):
            return


@contextlib.contextmanager
def marker_server(marker):
    server = MarkerServer(('127.0.0.1', 0), MarkerHandler)
    server.marker, server.queries, server.guard = marker, [], threading.Lock()
    thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': .05}, daemon=True)
    thread.start()
    try:
        yield server
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=1)


def routing_test(binary, bundle):
    # The same compiler/rules are exercised with two instrumented loopback upstreams.
    # No internet request is made by this routing stage; no provider IP is invented.
    deadline = time.monotonic() + 120
    with marker_server('192.0.2.11') as normal, marker_server('192.0.2.12') as stream:
        servers = {'normal': normal, 'onestream': stream}
        ports = {key: value.server_address[1] for key, value in servers.items()}
        normal_domain, split = test_domains(bundle)
        domains = {normal_domain}
        if split:
            domains.add(split)
        # Exercise every distinct compiled rule and an explicit subdomain for user rules.
        domains.update(bundle['rules'])
        domains.update('vpscheck.' + domain for domain in bundle['custom'] if len(domain) < 244)
        port = choose_port()
        with tempfile.TemporaryDirectory(prefix='vps-smartdns-route-') as directory:
            with instance(binary, compile_config(bundle, port, ports), directory, port):
                for domain in sorted(domains):
                    if time.monotonic() >= deadline:
                        raise ConfigError('隔离分流测试超过 120 秒，未修改现行配置')
                    wanted = selected_group(bundle['rules'], domain)
                    other = 'onestream' if wanted == 'normal' else 'normal'
                    before = {key: value.queries.count(domain) for key, value in servers.items()}
                    result = dns_query('127.0.0.1', port, domain, timeout=3)
                    if result['answers'] != [servers[wanted].marker]:
                        raise ConfigError('隔离分流测试失败：返回结果与预期群组不一致')
                    if servers[wanted].queries.count(domain) <= before[wanted] or servers[other].queries.count(domain) != before[other]:
                        raise ConfigError('隔离分流测试失败：查询进入非预期上游群组')
        if bundle['mode'] == 'normal' and stream.queries:
            raise ConfigError('普通模式隔离检查失败：产生了分流请求')
    print(f'本机分流路径检查通过：{len(domains)} 个域名规则/边界经隔离回环上游计数核对。', flush=True)


def test_candidate(directory, mode, binary):
    bundle = load_bundle(directory, mode)
    print('配置结构与语义检查通过。', flush=True)
    if mode == '1stream':
        doh_test(bundle)
    routing_test(binary, bundle)
    port = choose_port()
    with tempfile.TemporaryDirectory(prefix='vps-smartdns-probe-') as directory:
        with instance(binary, compile_config(bundle, port), directory, port) as process:
            print('配置检查通过：固定版本 SmartDNS 已加载完整候选配置。', flush=True)
            print('等待本机 DNS 就绪（最多 40 秒，须通过普通/分流 UDP/TCP 检查）。', flush=True)
            wait_probe_local(port, bundle, process)
    print('候选测试完成；未接管系统 DNS，未更改现行配置。', flush=True)


def main(argv):
    action = argv[0]
    if action == 'host':
        return 0 if len(argv) == 2 and host_ok(argv[1]) else 1
    if action == 'rules':
        rules_parse(argv[1])
    elif action == 'validate':
        load_bundle(argv[1], argv[2])
    elif action == 'generate':
        bundle = load_bundle(argv[1], argv[2])
        config = compile_config(bundle, int(argv[4]))
        target = Path(argv[3])
        if target.is_symlink():
            raise ConfigError('拒绝写入符号链接配置')
        with open(target, 'w', encoding='utf-8', newline='\n') as output:
            output.write(config)
        target.chmod(0o600)
    elif action == 'test':
        test_candidate(argv[1], argv[2], argv[3])
    elif action == 'probe':
        probe_local(int(argv[1]), load_bundle(argv[2], argv[3]))
    elif action == 'summary':
        new = rules_parse(argv[2])
        old = rules_parse(argv[1]) if Path(argv[1]).is_file() else {}
        digest = hashlib.sha256(Path(argv[2]).read_bytes()).hexdigest()
        print(f'官方规则 SHA-256: {digest}\n域名 {len(new)}；新增 {len(new.keys() - old.keys())}；移除 {len(old.keys() - new.keys())}。')
    else:
        raise ConfigError('不支持的配置操作')
    return 0


if __name__ == '__main__':
    # Signal handlers unwind temporary instances and private temporary directories.
    def interrupted(signum, _frame):
        raise KeyboardInterrupt
    for signum in (signal.SIGTERM, signal.SIGHUP) if hasattr(signal, 'SIGHUP') else (signal.SIGTERM,):
        signal.signal(signum, interrupted)
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        print('配置测试已中断；临时实例已清理。', file=sys.stderr)
        sys.exit(130)
    except ConfigError as error:
        print('错误：' + str(error), file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError, IndexError, http.client.HTTPException, subprocess.SubprocessError):
        # Never print raw exception strings: they can contain the private provider hostname.
        print('错误：配置读取、网络或测试进程失败；实际接入地址未公开。', file=sys.stderr)
        sys.exit(1)
PY
}

sd_valid_host() { sd_config_python host "$1"; }
sd_validate_bundle() { sd_config_python validate "$1" "$2"; }
sd_generate() { sd_config_python generate "$1" "$2" "$3" "${4:-53}"; }
sd_probe_local() { sd_config_python probe "$1" "$2" "$3"; }
sd_test_candidate() { sd_config_python test "$1" "$2" "$SD_BIN"; }
sd_rules_summary() { sd_config_python summary "$1" "$2"; }

sd_download_rules() (
    local destination=$1 temporary
    umask 077
    temporary=$(mktemp "${destination}.download.XXXXXX") || return 1
    trap 'rm -f -- "$temporary"' EXIT
    if ! curl --noproxy '*' --proto '=https' --proto-redir '=https' --tlsv1.2 \
        -fsSL --connect-timeout 10 --max-time 60 --retry 2 --max-filesize 2000000 \
        'https://raw.githubusercontent.com/1-stream/1stream-public-utils/main/stream.smartdns.list' \
        -o "$temporary"; then
        printf '官方规则下载失败；原规则保持不变。\n' >&2
        return 1
    fi
    sd_config_python rules "$temporary" || return 1
    mv -f -- "$temporary" "$destination"
)
