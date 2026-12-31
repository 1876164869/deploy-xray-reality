#!/usr/bin/env bash
# Ubuntu installer for pure-IPv4 Xray VLESS/REALITY, broadband TCP tuning, and UTC traffic accounting.
set -euo pipefail
umask 077

usage() {
    cat <<'HELP'
Usage: sudo bash deploy-xray-reality.sh PUBLIC_IP_OR_DOMAIN [options]
  --port PORT           Public TCP port (default: 443)
  --server-name NAME    REALITY TLS server name (default: aws.amazon.com)
  --target HOST:PORT    REALITY TLS target (default: SERVER_NAME:443)
  --name NAME           Initial device name (default: router)
  --interface IFACE     WAN interface (default: default-route interface)
  --no-sysctl           Skip kernel TCP/BBR/IPv4-only sysctl tuning

Run on a fresh Ubuntu VPS with systemd (pure IPv4 + broadband TCP/BBR tuning).
Re-running with the same arguments upgrades Xray while keeping existing accounts.
Use sudo xray-reality-user --help to manage accounts.
HELP
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
if [[ $# -eq 0 ]]; then usage >&2; exit 2; fi
if [[ $1 == --help || $1 == -h ]]; then usage; exit 0; fi
public_host=$1
shift
port=443
server_name=aws.amazon.com
target=''
name=router
interface=''
apply_sysctl=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-sysctl) apply_sysctl=0; shift; continue ;;
    esac
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "Missing value for $1"
    case "$1" in
        --port) port=$2 ;;
        --server-name) server_name=$2 ;;
        --target) target=$2 ;;
        --name) name=$2 ;;
        --interface) interface=$2 ;;
        *) die "Unknown option $1" ;;
    esac
    shift 2
done
[[ $EUID -eq 0 ]] || die 'Run the installer with sudo.'
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 && port != 10085 )) || die 'Invalid TCP port; 10085 is reserved for statistics.'
[[ -d /run/systemd/system ]] || die 'A running systemd instance is required.'
. /etc/os-release
[[ $ID == ubuntu ]] || die 'This installer targets Ubuntu.'

exec 9>/run/xray-reality-install.lock
flock -n 9 || die 'Another installer instance is running.'
if systemctl cat xray.service >/dev/null 2>&1 || command -v xray >/dev/null 2>&1; then
    die 'An existing Xray installation was detected; use a fresh host.'
fi

version=v26.12.22
case "$(dpkg --print-architecture)" in
    amd64) architecture=64; digest=70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e ;;
    arm64) architecture=arm64-v8a; digest=8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6 ;;
    *) die 'Supported Ubuntu architectures are amd64 and arm64.' ;;
esac

packages=(ca-certificates curl openssl unzip python3 iproute2 vnstat logrotate)
for package in "${packages[@]}"; do
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null || true) != installed ]]; then
        apt-get -o Acquire::Retries=3 update
        DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y --no-install-recommends "${packages[@]}"
        break
    fi
done

if [[ -z $interface ]]; then
    interface=$(ip -4 route show default | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
fi
[[ $interface =~ ^[[:alnum:]_.-]+$ ]] && ip link show dev "$interface" >/dev/null || die 'WAN interface not found. Specify it with --interface.'

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
binary=/usr/local/lib/xray-reality/xray
xray_changed=0
if ! systemctl is-active --quiet xray-reality.service; then
    for listen_port in "$port" 10085; do
        [[ -z $(ss -H -ltn "sport = :$listen_port") ]] || die "TCP port $listen_port is already in use."
    done
fi

# Replace a file only when its content, owner or permissions differ.
put() {
    local source=$1 path=$2 mode=$3 group=${4:-root} staged
    if [[ -f $path && ! -L $path ]] && cmp -s "$source" "$path" &&
        [[ $(stat -c '%a:%U:%G' "$path") == "$mode:root:$group" ]]; then
        return
    fi
    staged=$(mktemp "${path}.XXXXXX")
    install -m "$mode" -o root -g "$group" "$source" "$staged"
    mv -fT -- "$staged" "$path"
}

if ! getent passwd xray-reality >/dev/null; then
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin xray-reality
fi
[[ $(id -u xray-reality) != 0 && $(id -gn xray-reality) == xray-reality ]] || die 'Unexpected xray-reality service account.'
install -d -m 755 /usr/local/lib/xray-reality
install -d -m 750 -o root -g xray-reality /etc/xray-reality
install -d -m 700 -o xray-reality -g xray-reality /var/log/xray-reality
install -d -m 700 /var/lib/xray-reality

apply_kernel_tuning() {
    local backup=/etc/xray-reality/sysctl-backup.env
    local mem_mb buf_max tcp_mem key
    if [[ ! -f $backup ]]; then
        : >"$tmp/sysctl-backup.env"
        for key in \
            net.core.rmem_default net.core.wmem_default net.core.rmem_max net.core.wmem_max \
            net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_mem \
            net.core.default_qdisc net.ipv4.tcp_congestion_control \
            net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen \
            net.ipv4.tcp_notsent_lowat net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl \
            net.ipv4.tcp_keepalive_probes net.ipv4.tcp_tw_reuse \
            net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog \
            net.ipv4.ip_local_port_range \
            net.ipv6.conf.all.disable_ipv6 net.ipv6.conf.default.disable_ipv6 \
            net.ipv6.conf.all.autoconf net.ipv6.conf.default.autoconf \
            net.ipv6.conf.all.accept_ra net.ipv6.conf.default.accept_ra; do
            if sysctl -n "$key" >/dev/null 2>&1; then
                printf '%s=%s\n' "$key" "$(sysctl -n "$key")" >>"$tmp/sysctl-backup.env"
            fi
        done
        install -m 600 -o root -g root "$tmp/sysctl-backup.env" "$backup"
    fi

    cat >"$tmp/bbr.conf" <<'MOD'
tcp_bbr
sch_fq
MOD
    install -d -m 755 /etc/modules-load.d
    put "$tmp/bbr.conf" /etc/modules-load.d/99-xray-bbr.conf 644
    modprobe -q tcp_bbr 2>/dev/null || true
    modprobe -q sch_fq 2>/dev/null || true

    mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    if (( mem_mb < 384 )); then
        buf_max=16777216
        tcp_mem='12288 18432 24576'
    elif (( mem_mb < 900 )); then
        buf_max=33554432
        tcp_mem='24576 32768 49152'
    else
        buf_max=33554432
        tcp_mem='65536 131072 196608'
    fi

    cat >"$tmp/sysctl.conf" <<SYSCTL
# Managed by deploy-xray-reality.sh (pure-IPv4 + broadband TCP/BBR tuning, ${mem_mb}MiB RAM)
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = ${buf_max}
net.core.wmem_max = ${buf_max}
net.ipv4.tcp_rmem = 4096 262144 ${buf_max}
net.ipv4.tcp_wmem = 4096 131072 ${buf_max}
net.ipv4.tcp_mem = ${tcp_mem}

net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_tw_reuse = 1
net.core.netdev_max_backlog = 8192
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 10000 65535

# Pure IPv4
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.all.autoconf = 0
net.ipv6.conf.default.autoconf = 0
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
SYSCTL
    install -d -m 755 /etc/sysctl.d
    put "$tmp/sysctl.conf" /etc/sysctl.d/99-xray-reality-tuning.conf 644
    sysctl -e -p /etc/sysctl.d/99-xray-reality-tuning.conf >/dev/null
    tc qdisc replace dev "$interface" root fq 2>/dev/null || true
}

if (( apply_sysctl )); then
    apply_kernel_tuning
fi

if [[ ! -x $binary || $("$binary" version | awk 'NR==1 {print $2}') != "${version#v}" ]]; then
    asset=Xray-linux-${architecture}.zip
    curl -4 -fLsS --retry 3 --connect-timeout 12 --max-time 180 \
        "https://github.com/XTLS/Xray-core/releases/download/$version/$asset" -o "$tmp/xray.zip"
    printf '%s  %s\n' "$digest" "$tmp/xray.zip" | sha256sum --check --status || die 'Xray release archive checksum mismatch.'
    unzip -p "$tmp/xray.zip" xray >"$tmp/xray"
    put "$tmp/xray" "$binary" 755
    xray_changed=1
fi

cat >"$tmp/user" <<'PY'
#!/usr/bin/python3
"""Manage one device at a time on an Xray REALITY deployment."""
import argparse
import fcntl
import grp
import json
import os
import pathlib
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
import ipaddress

BASE = pathlib.Path('/etc/xray-reality')
GENERATIONS = BASE / 'deployments'
CURRENT = BASE / 'current'
XRAY = '/usr/local/lib/xray-reality/xray'
SERVICE = 'xray-reality.service'
GID_NAME = 'xray-reality'
READY_TIMEOUT = 15.0


def device_name(name):
    if not re.fullmatch(r'[a-zA-Z0-9_-]{1,32}', name):
        raise ValueError('Use 1–32 letters, digits, underscores or hyphens for a device name.')
    return name


def host(value, dns_only=False):
    raw = value.removeprefix('[').removesuffix(']')
    if not dns_only:
        try:
            address = ipaddress.ip_address(raw)
        except ValueError:
            pass
        else:
            if '%' in raw or address.version == 6:
                raise ValueError('IPv6 addresses are unsupported in pure-IPv4 mode.')
            return str(address)
    labels = value.rstrip('.').lower().split('.')
    if len(value) > 253 or len(labels) < 2 or not all(
        re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in labels
    ):
        raise ValueError('Specify a valid DNS name or IP address.')
    return '.'.join(labels)


def listener():
    return '0.0.0.0'


def client_record(name):
    return {'name': device_name(name), 'id': str(uuid.uuid4()), 'sid': secrets.token_hex(8)}


def link(state, client):
    params = state['params']
    query = urllib.parse.urlencode({
        'type': 'tcp', 'encryption': 'none', 'security': 'reality', 'flow': 'xtls-rprx-vision',
        'sni': params['server_name'], 'fp': 'chrome', 'pbk': state['public_key'], 'sid': client['sid'],
    })
    name = urllib.parse.quote(client['name'])
    return f"vless://{client['id']}@{params['host']}:{params['port']}?{query}#{name}"


def new_inbound(state):
    params = state['params']
    address = listener()
    if params['host'].startswith('[') and address != '::':
        raise ValueError('An IPv6 public address requires IPv6 support on the server.')
    return {
        'tag': 'reality', 'listen': address, 'port': params['port'], 'protocol': 'vless',
        'settings': {'decryption': 'none'},
        'streamSettings': {'network': 'raw', 'security': 'reality', 'realitySettings': {
            'target': params['target'], 'serverNames': [params['server_name']], 'privateKey': state['private_key'],
        }},
    }


def set_clients(config, state):
    clients = state['clients']
    inbounds = config['inbounds']
    inbound = next((item for item in inbounds if item['tag'] == 'reality'), None)
    if not clients:
        if inbound is not None:
            inbounds.remove(inbound)
        return
    if inbound is None:
        inbound = new_inbound(state)
        inbounds.append(inbound)
    inbound['settings']['users'] = [
        {'id': client['id'], 'email': client['name'], 'flow': 'xtls-rprx-vision'} for client in clients
    ]
    inbound['streamSettings']['realitySettings']['shortIds'] = [client['sid'] for client in clients]


def render(state):
    config = {
        'log': {'loglevel': 'warning', 'access': '/var/log/xray-reality/access.log'},
        'stats': {},
        'api': {'tag': 'stats-api', 'listen': '127.0.0.1:10085', 'services': ['StatsService']},
        'policy': {'levels': {'0': {'statsUserUplink': True, 'statsUserDownlink': True}}},
        'inbounds': [],
        'outbounds': [{
            'protocol': 'freedom',
            'tag': 'direct',
            'streamSettings': {'sockopt': {'domainStrategy': 'ForceIPv4'}},
        }],
    }
    set_clients(config, state)
    return config


def current_generation():
    if not CURRENT.is_symlink():
        if CURRENT.exists():
            raise ValueError(f'Unexpected deployment path: {CURRENT}.')
        return None
    directory = CURRENT.resolve(strict=True)
    if directory.parent != GENERATIONS or not directory.name.startswith('gen-'):
        raise ValueError('Unexpected Xray deployment pointer.')
    return directory


def read_json(path):
    return json.loads(path.read_text())


def switch_to(directory):
    temporary = BASE / f'.current-{secrets.token_hex(8)}'
    try:
        temporary.symlink_to(directory.relative_to(BASE))
        os.replace(temporary, CURRENT)
    finally:
        temporary.unlink(missing_ok=True)


def stage(state, config):
    gid = grp.getgrnam(GID_NAME).gr_gid
    GENERATIONS.mkdir(mode=0o750, exist_ok=True)
    os.chown(GENERATIONS, 0, gid)
    GENERATIONS.chmod(0o750)
    directory = pathlib.Path(tempfile.mkdtemp(prefix='gen-', dir=GENERATIONS))
    try:
        os.chown(directory, 0, gid)
        directory.chmod(0o750)
        for name, value in [('state.json', state), ('config.json', config)]:
            (directory / name).write_text(json.dumps(value, indent=2) + '\n')
        config_path = directory / 'config.json'
        os.chown(config_path, 0, gid)
        config_path.chmod(0o640)
        validation = subprocess.run(
            ['runuser', '-u', GID_NAME, '--', XRAY, 'run', '-test', '-config', config_path],
            capture_output=True, text=True, timeout=15,
        )
        if validation.returncode:
            raise ValueError('Xray configuration test failed:\n' + (validation.stdout + validation.stderr).strip())
    except BaseException:
        shutil.rmtree(directory)
        raise
    return directory


def prune():
    active = current_generation()
    if active is not None:
        for directory in GENERATIONS.glob('gen-*'):
            if directory != active and directory.is_dir() and not directory.is_symlink():
                shutil.rmtree(directory)


def cleanup_legacy():
    state_path = BASE / 'state.json'
    config_path = BASE / 'config.json'
    links_path = pathlib.Path('/root/xray-reality-links.txt')
    if not os.path.lexists(state_path):
        return

    def require_managed_file(path):
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_nlink != 1:
            raise ValueError('not a standard installer file')

    try:
        require_managed_file(state_path)
        active = read_json(current_generation() / 'state.json')
        legacy = read_json(state_path)
        if set(legacy) != {'params', 'private_key', 'public_key', 'clients'}:
            raise ValueError('unrecognized legacy state')
        legacy_params = dict(legacy['params'])
        legacy_users = legacy_params.pop('users')
        if (not legacy_users or legacy_users != [client['name'] for client in legacy['clients']]
                or legacy_params != active['params']
                or any(legacy[key] != active[key] for key in ('private_key', 'public_key'))):
            raise ValueError('legacy credentials do not match this deployment')

        present = []
        if os.path.lexists(config_path):
            require_managed_file(config_path)
            expected = render(legacy)
            # The first installer used a fixed IPv6 wildcard and no ::/128 rule.
            expected['inbounds'][0]['listen'] = '::'
            if 'routing' in expected:
                expected['routing']['rules'][0]['ip'].remove('::/128')
            if read_json(config_path) != expected:
                raise ValueError('legacy configuration has been edited')
            present.append(config_path)
        if os.path.lexists(links_path):
            require_managed_file(links_path)
            expected = ''.join(link(legacy, client) + '\n' for client in legacy['clients'])
            if links_path.read_text() != expected:
                raise ValueError('legacy links file has been edited')
            present.append(links_path)
        for path in [*present, state_path]:
            path.unlink()
    except (OSError, KeyError, TypeError, ValueError) as error:
        print(f'Warning: Could not finish legacy credential cleanup ({error}).', file=sys.stderr)


def probe_tls(params):
    target = params['target']
    server_name = params['server_name']
    try:
        request = subprocess.run([
            'openssl', 's_client', '-4', '-connect', target, '-servername', server_name,
            '-verify_hostname', server_name, '-verify_return_error', '-tls1_3', '-alpn', 'h2',
        ], input='', capture_output=True, text=True, timeout=15)
    except subprocess.TimeoutExpired as error:
        raise ValueError(f'REALITY target {target}: TLS probe timed out after 15 seconds.') from error
    if request.returncode:
        details = [line for line in request.stderr.splitlines() if line.strip() and line.strip() != 'DONE']
        reason = details[-1] if details else f'TLS probe exited with status {request.returncode}'
        raise ValueError(f'REALITY target {target}: {reason}')
    if 'ALPN protocol: h2' not in request.stdout.splitlines():
        raise ValueError(f'REALITY target {target}: server did not negotiate ALPN h2.')


def prepare(public_host, port, server_name, target, initial_name, interface):
    public_host = host(public_host)
    server_name = host(server_name, dns_only=True)
    if target:
        if ':' not in target:
            raise ValueError('Use HOST:PORT for --target.')
        target_host, target_port = target.rsplit(':', 1)
        if not re.fullmatch(r'[1-9][0-9]{0,4}', target_port) or int(target_port) > 65535:
            raise ValueError('Invalid REALITY target port.')
        target = f'{host(target_host)}:{target_port}'
    else:
        target = f'{server_name}:443'
    device_name(initial_name)
    params = dict(host=public_host, port=int(port), server_name=server_name, target=target, interface=interface)
    current = current_generation()
    previous_state = (current or BASE) / 'state.json'
    if previous_state.exists():
        state = read_json(previous_state)
        state['params'].pop('users', None)  # Preserve users created by the older installer.
        if state['params'] != params:
            raise ValueError('Run again with the original endpoint settings. Manage devices with xray-reality-user.')
    else:
        probe_tls(params)
        keys = {}
        for line in subprocess.check_output([XRAY, 'x25519'], text=True, timeout=8).splitlines():
            name, separator, value = line.partition(':')
            if separator:
                keys[name.lower().replace(' ', '')] = value.strip()
        private = keys.get('privatekey', '')
        public = keys.get('password(publickey)') or keys.get('password') or keys.get('publickey', '')
        if not all(re.fullmatch(r'[A-Za-z0-9_-]{43}', key) for key in (private, public)):
            raise ValueError('Unexpected x25519 key output from Xray.')
        state = dict(params=params, private_key=private, public_key=public, clients=[client_record(initial_name)])

    config = render(state)
    if current is not None and read_json(current / 'state.json') == state and read_json(current / 'config.json') == config:
        print('unchanged')
        return
    switch_to(stage(state, config))
    print('changed')


def wait_ready():
    deadline = time.monotonic() + READY_TIMEOUT
    while (remaining := deadline - time.monotonic()) > 0:
        if subprocess.run(['systemctl', 'is-failed', '--quiet', SERVICE]).returncode == 0:
            raise ValueError(f'Xray failed to start. Check journalctl -u {SERVICE}.')
        try:
            result = subprocess.run(
                [XRAY, 'api', 'statsquery', '-server=127.0.0.1:10085', '-pattern=user>>>'],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=min(4, remaining),
            )
        except subprocess.TimeoutExpired:
            continue
        if result.returncode == 0:
            return
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(0.4, remaining))
    raise ValueError(f'Xray statistics API was not ready within {READY_TIMEOUT:g} seconds. Check journalctl -u {SERVICE}.')


def restart_and_check():
    subprocess.run(['systemctl', 'restart', SERVICE], check=True, timeout=25)
    wait_ready()


def apply_change(current, state, config, revoking):
    candidate = stage(state, config)
    running = subprocess.run(['systemctl', 'is-active', '--quiet', SERVICE]).returncode == 0
    published = False
    try:
        if running:
            try:
                subprocess.run(['systemctl', 'start', 'xray-reality-usage.service'], check=True, timeout=20)
            except (OSError, subprocess.SubprocessError):
                if not revoking:
                    raise
                print('Warning: Latest traffic sample failed; proceeding with revocation.', file=sys.stderr)
        switch_to(candidate)
        published = True
        if running:
            restart_and_check()
    except (OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        if published:
            switch_to(current)
            if running:
                try:
                    restart_and_check()
                except (OSError, ValueError, subprocess.SubprocessError):
                    raise ValueError(f'{error} Previous account configuration was restored; check journalctl -u {SERVICE}.') from error
        raise
    finally:
        if current_generation() != candidate:
            shutil.rmtree(candidate)
    prune()


def manage(args):
    current = current_generation()
    if current is None:
        raise ValueError('Run deploy-xray-reality.sh before managing devices.')
    state = read_json(current / 'state.json')
    if args.command == 'list':
        for client in state['clients']:
            print(client['name'])
        return
    device_name(args.name)
    existing = next((client for client in state['clients'] if client['name'] == args.name), None)
    if args.command == 'show':
        if not existing:
            raise ValueError('Device not found. Use list to see current names.')
        print(link(state, existing))
        return
    if args.command == 'add':
        if existing:
            raise ValueError('Device already exists. Use show to retrieve its link.')
        new = client_record(args.name)
        state['clients'].append(new)
    else:
        if not existing:
            raise ValueError('Device not found. Use list to see current names.')
        state['clients'].remove(existing)
    config = read_json(current / 'config.json')
    set_clients(config, state)
    apply_change(current, state, config, revoking=args.command == 'delete')
    print(link(state, new) if args.command == 'add' else f'Removed {args.name}.')


def main():
    if os.geteuid() != 0:
        raise ValueError('Run xray-reality-user with sudo.')
    os.umask(0o077)
    if len(sys.argv) > 1 and sys.argv[1] == '_prepare':
        # The Bash installer already holds the same lock.
        prepare(*sys.argv[2:])
        return
    if len(sys.argv) == 2 and sys.argv[1] == '_wait_ready':
        wait_ready()
        return
    if len(sys.argv) == 2 and sys.argv[1] == '_finish_install':
        prune()
        cleanup_legacy()
        return
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('list', help='list device names')
    for command, description in [
        ('add', 'create one device and print its link'),
        ('show', 'print one existing device link'),
        ('delete', 'revoke one device and retain its traffic history'),
    ]:
        sub = commands.add_parser(command, help=description)
        sub.add_argument('name')
    args = parser.parse_args()
    with open('/run/xray-reality-install.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        manage(args)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        raise SystemExit(130)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        raise SystemExit(f'Error: {error}')
PY
put "$tmp/user" /usr/local/bin/xray-reality-user 755
prepared=$(/usr/local/bin/xray-reality-user _prepare "$public_host" "$port" "$server_name" "$target" "$name" "$interface")
if [[ $prepared == changed ]]; then xray_changed=1; fi

cat >"$tmp/xray.service" <<'UNIT'
[Unit]
Description=Xray VLESS REALITY
After=network-online.target
Wants=network-online.target

[Service]
User=xray-reality
Group=xray-reality
ExecStart=/usr/local/lib/xray-reality/xray run -config /etc/xray-reality/current/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNOFILE=524288
NoNewPrivileges=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/log/xray-reality
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
if ! cmp -s "$tmp/xray.service" /etc/systemd/system/xray-reality.service; then xray_changed=1; fi
put "$tmp/xray.service" /etc/systemd/system/xray-reality.service 644

cat >"$tmp/usage" <<'PY'
#!/usr/bin/python3
"""Store per-client byte deltas and report them by UTC day or billing period."""
import argparse
import datetime as dt
import json
import pathlib
import sqlite3
import subprocess

DB = '/var/lib/xray-reality/traffic.sqlite3'
XRAY = '/usr/local/lib/xray-reality/xray'
SERVICE = 'xray-reality.service'
API_ADDRESS = '127.0.0.1:10085'


def invocation_id():
    return subprocess.check_output(
        ['systemctl', 'show', SERVICE, '-p', 'InvocationID', '--value'], text=True, timeout=4
    ).strip()


def collect(db):
    # The write transaction serializes manual and timer-driven collectors.
    db.execute('BEGIN IMMEDIATE')
    generation = invocation_id()
    if not generation or generation == '0' * 32:
        return
    output = subprocess.check_output(
        [XRAY, 'api', 'statsquery', '-server=' + API_ADDRESS, '-pattern=user>>>'], text=True, timeout=8
    )
    if generation != invocation_id():
        raise RuntimeError('Xray restarted during collection; retry on the next sample.')
    data = json.loads(output)
    utc_day = dt.datetime.now(dt.timezone.utc).date().isoformat()
    for stat in data.get('stat') or []:
        name = stat['name']
        parts = name.split('>>>')
        if len(parts) != 4 or parts[0] != 'user' or parts[2] != 'traffic' or parts[3] not in ('uplink', 'downlink'):
            continue
        _, device, _, direction = parts
        value = int(stat.get('value', 0))
        previous = db.execute('SELECT generation, value FROM counters WHERE name = ?', (name,)).fetchone()
        baseline = previous[1] if previous and previous[0] == generation and value >= previous[1] else 0
        delta = value - baseline
        db.execute('INSERT INTO counters VALUES (?, ?, ?) ON CONFLICT(name) DO UPDATE SET generation=excluded.generation, value=excluded.value',
                   (name, generation, value))
        if delta:
            db.execute('INSERT INTO usage VALUES (?, ?, ?, ?) ON CONFLICT(day, device, direction) DO UPDATE SET bytes=bytes+excluded.bytes',
                       (utc_day, device, direction, delta))


def cycle_start(today):
    start = today.replace(day=5)
    if today < start:
        start = (today.replace(day=1) - dt.timedelta(days=1)).replace(day=5)
    return start


def report(db, mode):
    today = dt.datetime.now(dt.timezone.utc).date()
    start = cycle_start(today) if mode == 'cycle' else today - dt.timedelta(days=29)
    print(f'UTC {start} through {today}; byte counts per device')
    fields = 'day, device' if mode == 'daily' else 'device'
    rows = db.execute(f'''SELECT {fields},
        sum(CASE WHEN direction = 'uplink' THEN bytes ELSE 0 END),
        sum(CASE WHEN direction = 'downlink' THEN bytes ELSE 0 END)
        FROM usage WHERE day >= ? AND day <= ? GROUP BY {fields} ORDER BY {fields}''', (str(start), str(today))).fetchall()
    print(('DAY\t' if mode == 'daily' else '') + 'DEVICE\tUPLOAD_BYTES\tDOWNLOAD_BYTES\tTOTAL_GiB')
    for *columns, up, down in rows:
        print(*columns, up, down, f'{(up + down) / (1024 ** 3):.4f}', sep='\t')
    if not rows:
        print('No traffic has been recorded for this range yet.')


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('mode', choices=['cycle', 'daily', 'collect'], default='cycle', nargs='?')
args = parser.parse_args()
if args.mode != 'collect' and not pathlib.Path(DB).exists():
    raise SystemExit('The first sample has not been collected yet.')
with sqlite3.connect(DB, timeout=10) as db:
    if args.mode == 'collect':
        db.executescript('''
            CREATE TABLE IF NOT EXISTS counters(name TEXT PRIMARY KEY, generation TEXT NOT NULL, value INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS usage(day TEXT NOT NULL, device TEXT NOT NULL, direction TEXT NOT NULL,
                bytes INTEGER NOT NULL, PRIMARY KEY(day, device, direction));
        ''')
        collect(db)
    else:
        report(db, args.mode)
PY
put "$tmp/usage" /usr/local/bin/xray-reality-usage 755

cat >"$tmp/collector.service" <<'UNIT'
[Unit]
Description=Store Xray per-device traffic counters
After=xray-reality.service

[Service]
Type=oneshot
ExecCondition=/usr/bin/systemctl is-active --quiet xray-reality.service
ExecStart=/usr/local/bin/xray-reality-usage collect
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/xray-reality
NoNewPrivileges=yes
UMask=0077
UNIT
cat >"$tmp/collector.timer" <<'UNIT'
[Unit]
Description=Sample Xray traffic counters every minute in UTC

[Timer]
OnCalendar=*-*-* *:*:00 UTC
AccuracySec=1s
Persistent=true

[Install]
WantedBy=timers.target
UNIT
put "$tmp/collector.service" /etc/systemd/system/xray-reality-usage.service 644
put "$tmp/collector.timer" /etc/systemd/system/xray-reality-usage.timer 644

cat >"$tmp/logrotate" <<'CONF'
/var/log/xray-reality/access.log {
    daily
    rotate 35
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    su xray-reality xray-reality
}
CONF
put "$tmp/logrotate" /etc/logrotate.d/xray-reality 644

install -d -m 755 /etc/systemd/system/vnstat.service.d
printf '[Service]\nEnvironment=TZ=UTC\n' >"$tmp/vnstat-utc"
changed=0
if ! cmp -s "$tmp/vnstat-utc" /etc/systemd/system/vnstat.service.d/xray-reality-utc.conf; then changed=1; fi
put "$tmp/vnstat-utc" /etc/systemd/system/vnstat.service.d/xray-reality-utc.conf 644
use_utc=0
if vnstat --showconfig | awk '$1 == "UseUTC" {found=1} END {exit !found}'; then use_utc=1; fi
awk -v iface="$interface" -v utc="$use_utc" '
    $1=="Interface" || $1=="MonthRotate" || (utc && $1=="UseUTC") {next}
    {print}
    END {printf "Interface \"%s\"\nMonthRotate 5\n", iface; if(utc) print "UseUTC 1"}
' /etc/vnstat.conf >"$tmp/vnstat.conf"
if ! cmp -s "$tmp/vnstat.conf" /etc/vnstat.conf; then changed=1; fi
put "$tmp/vnstat.conf" /etc/vnstat.conf 644

systemctl daemon-reload
systemctl enable --now vnstat.service
if (( changed )); then systemctl restart vnstat.service; fi
for attempt in {1..10}; do
    if vnstat --dbiflist 1 >"$tmp/vnstat-interfaces" 2>/dev/null; then break; fi
    if (( attempt == 10 )); then die 'vnStat did not create its database. Check journalctl -u vnstat.'; fi
    sleep 1
done
if ! tr ' ' '\n' <"$tmp/vnstat-interfaces" | grep -Fxq -- "$interface"; then
    runuser -u vnstat -- vnstat --add -i "$interface"
fi
systemctl enable --now logrotate.timer
systemctl reset-failed xray-reality.service 2>/dev/null || true
if (( xray_changed )) && systemctl is-active --quiet xray-reality.service; then
    systemctl start xray-reality-usage.service
    systemctl restart xray-reality.service
fi
systemctl enable --now xray-reality.service
/usr/local/bin/xray-reality-user _wait_ready
systemctl start xray-reality-usage.service
systemctl enable --now xray-reality-usage.timer
/usr/local/bin/xray-reality-user _finish_install

printf '\nXray %s ready (pure IPv4). Configured REALITY TCP port: %s.\n' "$version" "$port"
if (( apply_sysctl )); then
    printf 'Kernel tuning: cc=%s qdisc=%s rmem_max=%s ipv6_disabled=%s (backup: /etc/xray-reality/sysctl-backup.env)\n' \
        "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo n/a)" \
        "$(tc qdisc show dev "$interface" 2>/dev/null | awk 'NR==1 {print $2}')" \
        "$(sysctl -n net.core.rmem_max 2>/dev/null || echo n/a)" \
        "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo n/a)"
fi
printf 'Device names: sudo xray-reality-user list\n'
printf 'Retrieve one link: sudo xray-reality-user show NAME\n'
printf 'Add or revoke: sudo xray-reality-user add NAME   (or delete NAME)\n'
printf 'Per-device usage: sudo xray-reality-usage cycle   (or daily)\n'
printf 'WAN usage: TZ=UTC vnstat -i %s -d   (or -m, UTC day-5 billing)\n' "$interface"
