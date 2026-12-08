import argparse
import fcntl
import getpass
import grp
import gzip
import io
import json
import os
import pwd
import re
import secrets
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
from contextlib import closing, contextmanager
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath


def path(name):
    return Path(os.environ[name])


INSTALL = path('INSTALL_DIR')
RELAY = path('RELAY_DIR')
BACKUPS = path('RELAY_BACKUP_DIR')
CONFIG = BACKUPS / 'settings.json'
HAPROXY_CONFIG = path('RELAY_HAPROXY_CONFIG')
NGINX_CONFIG = path('RELAY_NGINX_CONFIG')
NGINX_DEFAULT = path('RELAY_NGINX_DEFAULT')
COLLECTOR = os.environ['RELAY_SERVICE']
COLLECTOR_LINK = path('RELAY_SERVICE_LINK')
SERVICE = os.environ['RELAY_BACKUP_SERVICE']
TIMER = os.environ['RELAY_BACKUP_TIMER']
SYSTEMD = Path('/etc/systemd/system')
CERTIFICATES = path('RELAY_BACKUP_TLS_DIR')
CALENDAR = {
    1: '*-*-* *:00:00 UTC', 3: '*-*-* 00/3:00:00 UTC', 6: '*-*-* 00/6:00:00 UTC',
    12: '*-*-* 00/12:00:00 UTC', 24: '*-*-* 00:00:00 UTC', 168: 'Mon *-*-* 00:00:00 UTC',
}
DEFAULTS = {'period': 12, 'retention': 7, 'scheduled': False, 'telegram': None}
ARCHIVE_NAME = re.compile(r'relay-\d{8}T\d{12}Z\.tar\.gz')
SERVICES = ('cron.service', 'nginx.service', 'haproxy.service', COLLECTOR)
DIRECTORIES = {
    'haproxy': HAPROXY_CONFIG.parent,
    'haproxy-state': Path('/var/lib/haproxy'),
    'collector-config': RELAY / 'config', 'traffic': RELAY / 'database',
    'collector-logs': RELAY / 'logs', 'collector-backups': RELAY / 'backups',
    'collector-exports': RELAY / 'exports', 'collector-run': RELAY / 'run',
    'site': path('RELAY_SITE_ROOT'), 'tls': path('RELAY_SITE_TLS_DIR'),
    'acme': path('RELAY_ACME_HOME'), 'acme-webroot': path('RELAY_ACME_WEBROOT'),
    'haproxy-unit': SYSTEMD / 'haproxy.service.d', 'collector-unit': SYSTEMD / (COLLECTOR + '.d'),
    'collector-code': RELAY / 'collector',
}
FILES = {
    'haproxy-default': Path('/etc/default/haproxy'), 'nginx-site': NGINX_CONFIG,
    'nginx-acme': path('RELAY_ACME_NGINX_CONFIG'), 'acme-cron': path('RELAY_ACME_CRON'),
    'site-certificate': CERTIFICATES / 'fullchain.pem', 'site-certificate-key': CERTIFICATES / 'privkey.pem',
    'haproxy-journal': RELAY / 'restored-haproxy-journal.log',
    'collector-definition': RELAY / 'systemd' / COLLECTOR,
}
PATHS = {**DIRECTORIES, **FILES}


class BackupError(Exception):
    pass


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def systemctl(*args):
    run('systemctl', *args)


def unit_state(unit):
    result = subprocess.run(('systemctl', 'show', '-p', 'LoadState', '-p', 'ActiveState',
                             '-p', 'UnitFileState', unit), text=True, stdout=subprocess.PIPE)
    values = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
    if result.returncode and values.get('LoadState') != 'not-found':
        raise BackupError(f'Не удалось определить состояние службы {unit}.')
    return {'active': values.get('ActiveState') in ('active', 'activating'),
            'enabled': values.get('UnitFileState') in ('enabled', 'enabled-runtime'),
            'masked': values.get('UnitFileState') in ('masked', 'masked-runtime'),
            'present': values.get('LoadState') not in (None, 'not-found')}


def require_packages(*packages):
    missing = []
    for package in packages:
        query = subprocess.run(('dpkg-query', '-W', '-f=${Status}', package), text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if query.stdout != 'install ok installed':
            missing.append(package)
    if missing:
        env = {**os.environ, 'DEBIAN_FRONTEND': 'noninteractive'}
        options = ('-o', 'Acquire::http::Timeout=30', '-o', 'Acquire::https::Timeout=30')
        run('apt-get', *options, 'update', env=env)
        run('apt-get', *options, '-y', '--no-install-recommends', 'install', *missing, env=env)


@contextmanager
def relay_lock(wait=False):
    if INSTALL != Path('/opt/RemnaSuper') or INSTALL.is_symlink() or os.geteuid() != 0:
        raise BackupError('Для бекапов требуется установленный RemnaSuper и права root.')
    descriptor = os.open(INSTALL, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX if wait else fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise BackupError('Релей занят другим действием RemnaSuper.') from exc
        yield
    finally:
        os.close(descriptor)


def prepare_storage():
    if BACKUPS.is_symlink() or BACKUPS.resolve() != BACKUPS:
        raise BackupError(f'Небезопасный каталог {BACKUPS}.')
    BACKUPS.mkdir(mode=0o700, exist_ok=True)
    BACKUPS.chmod(0o700)


def validate_settings(settings):
    if not isinstance(settings, dict) or set(settings) != set(DEFAULTS):
        raise BackupError('Некорректные настройки бекапов.')
    if (type(settings['period']) is not int or settings['period'] not in CALENDAR
            or type(settings['retention']) is not int or not 1 <= settings['retention'] <= 9999
            or type(settings['scheduled']) is not bool):
        raise BackupError('Некорректный период или лимит бекапов.')
    telegram = settings['telegram']
    if telegram is not None:
        if not isinstance(telegram, dict) or set(telegram) != {'token', 'chat', 'topic', 'password'}:
            raise BackupError('Некорректные настройки Telegram.')
        if not isinstance(telegram['token'], str) or not re.fullmatch(r'[0-9]{1,20}:[A-Za-z0-9_-]{1,128}', telegram['token']):
            raise BackupError('Введите токен в формате @BotFather.')
        chat = telegram['chat']
        if not isinstance(chat, str) or not re.fullmatch(r'(-?[1-9][0-9]{0,15}|@[A-Za-z0-9_]{1,32})', chat):
            raise BackupError('Укажите числовой Chat ID или @username группы либо канала.')
        if chat[0] != '@' and abs(int(chat)) >= 2 ** 52:
            raise BackupError('Chat ID выходит за допустимый диапазон.')
        topic = telegram['topic']
        if topic is not None and (type(topic) is not int or not 0 < topic < 2 ** 31):
            raise BackupError('Укажите Topic ID от 1 до 2147483647.')
        password = telegram['password']
        if not isinstance(password, str) or not password.strip() or any(char in password for char in '\r\n\x00'):
            raise BackupError('Нужен пароль шифрования без перевода строки.')
    return settings


def load_settings():
    if CONFIG.is_symlink() or BACKUPS.is_symlink():
        raise BackupError('Путь к настройкам бекапов содержит символическую ссылку.')
    try:
        return validate_settings(json.loads(CONFIG.read_text(encoding='utf-8')))
    except FileNotFoundError:
        return DEFAULTS.copy()


def write_settings(file, settings):
    validate_settings(settings)
    file.write_text(json.dumps(settings, ensure_ascii=False) + '\n', encoding='utf-8')
    file.chmod(0o600)


def archive_files():
    if not BACKUPS.is_dir():
        return []
    return sorted((file for file in BACKUPS.iterdir()
                   if ARCHIVE_NAME.fullmatch(file.name) and file.is_file() and not file.is_symlink()), reverse=True)


def prune_archives(limit):
    for file in archive_files()[limit:]:
        file.unlink()


class FileChanges:
    def __init__(self):
        self.changes = []

    def replace(self, target, source=None, metadata=None, link=None):
        if source is None and link is None and not os.path.lexists(target):
            return
        if target.parent.resolve() != target.parent:
            raise BackupError(f'Путь {target.parent} содержит символическую ссылку.')
        target.parent.mkdir(parents=True, exist_ok=True)
        workspace = Path(tempfile.mkdtemp(prefix='.remnasuper-backup-', dir=target.parent))
        candidate, previous = workspace / 'new', workspace / 'old'
        try:
            if link is not None:
                candidate.symlink_to(link)
            elif source is not None:
                if source.is_dir():
                    shutil.copytree(source, candidate)
                else:
                    shutil.copy2(source, candidate)
                if metadata:
                    apply_metadata(candidate, metadata)
                if target == FILES['site-certificate-key']:
                    candidate.chmod(0o600)
            existed = os.path.lexists(target)
            self.changes.append((target, workspace, existed))
            if existed:
                target.rename(previous)
            if os.path.lexists(candidate):
                candidate.rename(target)
        except BaseException:
            if not self.changes or self.changes[-1][1] != workspace:
                shutil.rmtree(workspace)
            raise

    def finish(self, rollback=False):
        for target, workspace, existed in reversed(self.changes):
            try:
                if rollback:
                    previous = workspace / 'old'
                    if not existed or os.path.lexists(previous):
                        if os.path.lexists(target):
                            target.rename(workspace / 'discard')
                        if existed:
                            previous.rename(target)
                shutil.rmtree(workspace)
            except OSError:
                print(f'Не удалось завершить операцию с {target}. Копия сохранена в {workspace}.', file=sys.stderr)


def apply_metadata(destination, metadata):
    for relative, member in reversed(metadata):
        target = destination / relative
        try:
            uid = 0 if member.uid == 0 else pwd.getpwnam(member.uname).pw_uid
            gid = 0 if member.gid == 0 else grp.getgrnam(member.gname).gr_gid
        except KeyError as exc:
            raise BackupError(f'Для {target.name} отсутствует системный пользователь или группа из архива.') from exc
        os.chown(target, uid, gid)
        target.chmod(member.mode & 0o777)
        os.utime(target, (member.mtime, member.mtime))


def apply_schedule(changes, settings, scratch, state=None):
    new_config = scratch / 'settings.json'
    write_settings(new_config, settings)
    changes.replace(CONFIG, new_config)
    timer_file = SYSTEMD / TIMER
    service_file = SYSTEMD / SERVICE
    for target in (service_file, timer_file):
        if os.path.lexists(target) and (target.is_symlink() or
                                        not target.read_bytes().startswith(b'# RemnaSuper\n')):
            raise BackupError(f'Путь {target} занят другим unit systemd.')
    if not settings['scheduled']:
        if timer_file.exists():
            systemctl('disable', '--now', TIMER)
        changes.replace(timer_file)
        changes.replace(service_file)
        systemctl('daemon-reload')
        return

    new_service = scratch / SERVICE
    new_timer = scratch / TIMER
    new_service.write_text(
        f'# RemnaSuper\n[Unit]\nDescription=RemnaSuper relay backup\n'
        f'After=network-online.target\n\n[Service]\nType=oneshot\nUMask=0077\n'
        f'ExecStart={INSTALL}/RemnaSuper --relay-backup\nTimeoutStartSec=45min\n', encoding='utf-8')
    new_timer.write_text(
        f'# RemnaSuper\n[Unit]\nDescription=RemnaSuper relay backup timer\n\n[Timer]\n'
        f'OnCalendar={CALENDAR[settings["period"]]}\nPersistent=true\nUnit={SERVICE}\n'
        f'\n[Install]\nWantedBy=timers.target\n', encoding='utf-8')
    for target, source in ((service_file, new_service), (timer_file, new_timer)):
        source.chmod(0o644)
        changes.replace(target, source)
    systemctl('daemon-reload')
    systemctl('enable' if state is None or state['enabled'] else 'disable', TIMER)
    systemctl('restart' if state is None or state['active'] else 'stop', TIMER)


def restore_timer_state(state):
    systemctl('daemon-reload')
    if (SYSTEMD / TIMER).exists():
        systemctl('enable' if state['enabled'] else 'disable', TIMER)
        systemctl('start' if state['active'] else 'stop', TIMER)
    else:
        subprocess.run(('systemctl', 'stop', TIMER), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def undo_timer_enable(state):
    if not state['enabled'] and (SYSTEMD / TIMER).is_file():
        subprocess.run(('systemctl', 'disable', '--now', TIMER), check=False)


def change_schedule(settings):
    before = unit_state(TIMER)
    changes = FileChanges()
    with tempfile.TemporaryDirectory(prefix='.schedule-', dir=BACKUPS) as directory:
        try:
            apply_schedule(changes, settings, Path(directory))
        except BaseException:
            undo_timer_enable(before)
            changes.finish(rollback=True)
            restore_timer_state(before)
            raise
        changes.finish()
    if not before['active']:
        systemctl('start', '--no-block', SERVICE)
    print('Расписание бекапов сохранено.')


def store_settings(settings):
    with tempfile.TemporaryDirectory(prefix='.settings-', dir=BACKUPS) as directory:
        temporary = Path(directory) / 'settings.json'
        write_settings(temporary, settings)
        temporary.replace(CONFIG)


def configure_telegram(settings):
    old = settings['telegram'] or {'token': '', 'chat': '', 'topic': None, 'password': ''}
    print('Добавьте бота в чат и разрешите ему отправлять сообщения и файлы.')
    token = getpass.getpass('Токен бота (Enter — оставить сохранённый): ').strip() or old['token']
    if not token:
        return
    chat = input(f'Chat ID или @username (Enter — {old["chat"] or "назад"}): ').strip() or old['chat']
    if not chat:
        return
    previous_topic = old['topic'] if chat == old['chat'] else None
    topic = input(f'Topic ID (0 — сбросить, Enter — {previous_topic or "пропустить"}): ').strip()
    if topic and not re.fullmatch(r'[0-9]{1,10}', topic):
        raise BackupError('Укажите числовой Topic ID.')
    password = getpass.getpass('Пароль шифрования архива (Enter — оставить сохранённый): ')
    if password and password != getpass.getpass('Повторите пароль: '):
        raise BackupError('Пароли не совпадают.')
    settings['telegram'] = {'token': token, 'chat': chat, 'topic': (int(topic) or None) if topic else previous_topic,
                            'password': password or old['password']}
    validate_settings(settings)
    require_packages('curl', 'gnupg')
    store_settings(settings)
    print('Отчёты в Telegram настроены.')
    message = 'RemnaSuper · Бекапы релея\nТестовое сообщение. Доставка отчётов работает.'
    if not send_telegram(settings['telegram'], 'sendMessage', {'text': message}):
        raise BackupError('Настройки сохранены. Тестовое сообщение не доставлено. Проверьте токен, чат, тему и доступ к сети.')
    print('Тестовое сообщение отправлено.')


def gpg_file(source, destination, password, encrypt, scratch):
    home = scratch / 'gnupg'
    home.mkdir(mode=0o700, exist_ok=True)
    mode = ('--symmetric', '--cipher-algo', 'AES256') if encrypt else ('--decrypt',)
    try:
        run('gpg', '--no-options', '--homedir', str(home), '--batch', '--no-tty', '--no-symkey-cache',
            '--pinentry-mode', 'loopback', '--passphrase-fd', '0', '--output', str(destination), *mode,
            '--', str(source), input=(password + '\n').encode('utf-8'),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError as exc:
        message = 'Не удалось зашифровать бекап для Telegram.' if encrypt else 'Не удалось расшифровать бекап. Проверьте пароль и целостность файла.'
        raise BackupError(message) from exc
    finally:
        subprocess.run(('gpgconf', '--homedir', str(home), '--kill', 'gpg-agent'),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def send_telegram(telegram, method, fields, *, document=None, timeout=30):
    endpoint = f'url = "https://api.telegram.org/bot{telegram["token"]}/{method}"\n'
    fields = {'chat_id': telegram['chat'], **fields}
    if telegram['topic'] not in (None, 1):
        fields['message_thread_id'] = telegram['topic']
    options = []
    for name, value in fields.items():
        options.extend(('--form-string', f'{name}={value}'))
    if document is not None:
        options.extend(('--form', f'document=@{document}'))
    response = subprocess.run(('curl', '-q', '--silent', '--connect-timeout', '15', '--max-time', str(timeout),
                               '--config', '-', *options), input=endpoint.encode('utf-8'), stdout=subprocess.PIPE)
    try:
        body = json.loads(response.stdout)
    except ValueError:
        return False
    return response.returncode == 0 and isinstance(body, dict) and body.get('ok') is True


def send_archive(encrypted, telegram):
    if encrypted.stat().st_size > 50_000_000:
        raise BackupError('Зашифрованный архив превышает лимит Telegram 50 МБ. Бекап сохранён локально.')
    caption = f'Бекап релея RemnaSuper · {datetime.now(timezone.utc):%Y-%m-%d %H:%M UTC}'
    if not send_telegram(telegram, 'sendDocument', {'caption': caption}, document=encrypted, timeout=600):
        raise BackupError('Telegram не принял архив. Проверьте токен, чат, тему и доступ к сети. Бекап сохранён локально.')
    print('Зашифрованный архив отправлен в Telegram.')


def relay_services():
    services = ['haproxy.service']
    if (RELAY / 'config/config.json').is_file():
        services.append(COLLECTOR)
    if NGINX_CONFIG.exists() or FILES['nginx-acme'].exists():
        services.append('nginx.service')
    if FILES['acme-cron'].exists():
        services.append('cron.service')
    return services


def site_certificates(config):
    keys = {'ssl_certificate': None, 'ssl_certificate_key': None}
    for line in config.read_text(encoding='utf-8').splitlines():
        match = re.fullmatch(r'\s*(ssl_certificate(?:_key)?)\s+([^\s;]+)\s*;\s*', line)
        if match:
            directive, argument = match.groups()
            if keys[directive] is not None:
                raise BackupError('Не удалось однозначно определить файлы TLS сайта-заглушки.')
            keys[directive] = Path(argument.strip('\"\''))
    if any(value is None or not value.is_absolute() or not value.is_file() for value in keys.values()):
        raise BackupError('Не найдены сертификат или закрытый ключ сайта-заглушки.')
    return keys['ssl_certificate'], keys['ssl_certificate_key']


def database_snapshot(scratch):
    collector = RELAY / 'collector/collector.py'
    if not (RELAY / 'config/config.json').exists():
        return None, None
    result = run('/usr/bin/python3', '-B', str(collector), 'database', text=True, stdout=subprocess.PIPE)
    source = Path(os.path.normpath(result.stdout.strip()))
    if (not source.is_absolute() or DIRECTORIES['traffic'] not in source.parents or
            DIRECTORIES['traffic'] not in source.resolve().parents):
        raise BackupError('Путь активной базы трафика выходит за каталог сборщика.')
    if not source.is_file():
        return None, None
    snapshot = scratch / 'traffic.sqlite3'
    with closing(sqlite3.connect(source.as_uri() + '?mode=ro', uri=True, timeout=10)) as database:
        with closing(sqlite3.connect(snapshot)) as copy:
            deadline = datetime.now(timezone.utc).timestamp() + 120

            def check_progress(_status, _remaining, _total):
                if datetime.now(timezone.utc).timestamp() > deadline:
                    raise BackupError('Превышено время создания снимка SQLite.')

            database.backup(copy, pages=256, progress=check_progress)
            if copy.execute('PRAGMA quick_check').fetchall() != [('ok',)]:
                raise BackupError('Снимок базы трафика не прошёл проверку SQLite.')
    return source, snapshot


def add_backup_path(archive, source, name, database, snapshot, ancestors=()):
    try:
        mode = source.stat().st_mode
    except FileNotFoundError:
        if source.is_symlink():
            raise BackupError(f'Не найдена цель ссылки {source}.')
        raise
    if stat.S_ISSOCK(mode):
        return
    if DIRECTORIES['traffic'] in source.parents and source.name.endswith(('-shm', '-wal')):
        return
    member = archive.gettarinfo(str(source), arcname=name)
    if stat.S_ISDIR(mode):
        resolved = source.resolve(strict=True)
        if source.is_symlink() or resolved in ancestors:
            raise BackupError(f'Нельзя включить в архив каталог по ссылке {source}.')
        archive.addfile(member)
        for item in sorted(source.iterdir()):
            add_backup_path(archive, item, f'{name}/{item.name}', database, snapshot, (*ancestors, resolved))
    elif stat.S_ISREG(mode):
        payload = snapshot if source == database else source
        with payload.open('rb') as content:
            member.size = os.fstat(content.fileno()).st_size
            archive.addfile(member, content)
    else:
        raise BackupError(f'Тип файла {source} не поддерживается при бекапе.')


def create_archive(settings, scratch):
    if not HAPROXY_CONFIG.is_file():
        raise BackupError(f'Не найдено {HAPROXY_CONFIG}. Сначала настройте релей.')
    database, snapshot = database_snapshot(scratch)
    sources = {key: item for key, item in PATHS.items() if os.path.lexists(item)
               and key not in ('site-certificate', 'site-certificate-key')}
    if 'collector-code' in sources:
        collector_path = sources['collector-code'].resolve(strict=True)
        if collector_path != RELAY / 'collector' and (collector_path.parent != RELAY or
                not re.fullmatch(r'code\.[A-Za-z0-9]{8}', collector_path.name)):
            raise BackupError('Не удалось определить безопасный каталог кода сборщика.')
        sources['collector-code'] = collector_path
    journal = scratch / 'haproxy-journal.log'
    with journal.open('wb') as output:
        previous_log = FILES['haproxy-journal']
        if previous_log.is_file():
            with previous_log.open('rb') as previous:
                shutil.copyfileobj(previous, output)
        run('journalctl', '-u', 'haproxy.service', '--no-pager', '--quiet', '-o', 'short-iso', stdout=output)
    sources['haproxy-journal'] = journal
    if NGINX_CONFIG.exists():
        cert, key = site_certificates(NGINX_CONFIG)
        tls_dir = DIRECTORIES['tls']
        if tls_dir not in cert.parents or tls_dir not in key.parents:
            sources.update({'site-certificate': cert, 'site-certificate-key': key})
    manifest = {'format': 1, 'version': os.environ['REMNASUPER_VERSION'], 'settings': settings,
                'services': {unit: unit_state(unit) for unit in relay_services()},
                'nginx_default_disabled': NGINX_DEFAULT.is_symlink() and NGINX_DEFAULT.readlink() == Path('/dev/null'),
                'timer': unit_state(TIMER),
                'database': database.relative_to(DIRECTORIES['traffic']).as_posix() if database else None}
    name = datetime.now(timezone.utc).strftime('relay-%Y%m%dT%H%M%S%fZ.tar.gz')
    temporary = scratch / name
    with tarfile.open(temporary, 'w:gz', dereference=True, compresslevel=3) as archive:
        data = json.dumps(manifest, ensure_ascii=False).encode('utf-8')
        info = tarfile.TarInfo('manifest.json')
        info.size, info.mode = len(data), 0o600
        archive.addfile(info, io.BytesIO(data))
        for slot, source in sorted(sources.items()):
            add_backup_path(archive, source, f'data/{slot}', database, snapshot)
    temporary.chmod(0o600)
    destination = BACKUPS / name
    temporary.replace(destination)
    prune_archives(settings['retention'])
    print(f'Бекап сохранён: {destination} ({destination.stat().st_size} байт).', flush=True)
    return destination


def validate_unit_state(state):
    if not isinstance(state, dict) or set(state) != {'active', 'enabled', 'masked', 'present'}:
        raise BackupError('Некорректное состояние службы в архиве.')
    if (any(type(value) is not bool for value in state.values()) or (state['masked'] and state['active'])
            or (not state['present'] and (state['active'] or state['enabled'] or state['masked']))):
        raise BackupError('Несовместимое состояние службы в архиве.')


def validate_manifest(manifest):
    if not isinstance(manifest, dict) or type(manifest.get('format')) is not int or manifest['format'] != 1:
        raise BackupError('Неподдерживаемый формат архива RemnaSuper.')
    services = manifest.get('services')
    if not isinstance(services, dict) or 'haproxy.service' not in services or set(services).difference(SERVICES):
        raise BackupError('В архиве отсутствует корректный список служб релея.')
    for state in services.values():
        validate_unit_state(state)
    validate_unit_state(manifest.get('timer'))
    validate_settings(manifest.get('settings'))
    database = manifest.get('database')
    if database is not None:
        if not isinstance(database, str):
            raise BackupError('Недопустимый путь базы трафика в архиве.')
        relative = PurePosixPath(database)
        if not relative.parts or relative.is_absolute() or '..' in relative.parts or relative.as_posix() != database:
            raise BackupError('Недопустимый путь базы трафика в архиве.')
    if type(manifest.get('nginx_default_disabled')) is not bool:
        raise BackupError('Некорректные настройки nginx в архиве.')
    return manifest


def unpack_archive(archive_path, destination):
    metadata = {}
    with gzip.open(archive_path, 'rb') as compressed, tarfile.open(fileobj=compressed, mode='r|') as archive:
        manifest = None
        seen = set()
        for member in archive:
            name = PurePosixPath(member.name)
            if (name.is_absolute() or '..' in name.parts or name.as_posix() != member.name
                    or name in seen or not (member.isfile() or member.isdir())):
                raise BackupError('В архиве обнаружен недопустимый путь или тип файла.')
            seen.add(name)
            if name.as_posix() == 'manifest.json' and member.isfile() and member.size <= 65536:
                with archive.extractfile(member) as contents:
                    manifest = validate_manifest(json.load(contents))
                continue
            if len(name.parts) < 2 or name.parts[0] != 'data' or name.parts[1] not in PATHS:
                raise BackupError('В архиве обнаружен неизвестный раздел.')
            slot = name.parts[1]
            relative = PurePosixPath(*name.parts[2:])
            if len(name.parts) == 2:
                if member.isdir() != (slot in DIRECTORIES):
                    raise BackupError(f'Некорректный тип раздела {slot}.')
                metadata[slot] = []
            if slot not in metadata or (len(name.parts) > 2 and slot in FILES):
                raise BackupError(f'Нарушена структура раздела {slot}.')
            metadata[slot].append((relative, member))
            target = destination / slot / relative
            if member.isdir():
                target.mkdir(mode=0o700)
            else:
                with archive.extractfile(member) as contents, target.open('xb') as output:
                    shutil.copyfileobj(contents, output)
        while compressed.read(1024 * 1024):
            pass

    config = destination / 'haproxy' / HAPROXY_CONFIG.name
    if manifest is None or not config.is_file() or not config.stat().st_size:
        raise BackupError('В архиве отсутствует описание или рабочая конфигурация HAProxy.')
    database = manifest['database']
    if database:
        database_file = destination / 'traffic' / database
        with closing(sqlite3.connect(database_file.as_uri() + '?mode=ro', uri=True)) as connection:
            if connection.execute('PRAGMA quick_check').fetchall() != [('ok',)]:
                raise BackupError('База трафика в архиве повреждена.')
    if ('site-certificate' in metadata) != ('site-certificate-key' in metadata):
        raise BackupError('В архиве неполный комплект TLS сайта-заглушки.')
    if 'site-certificate' in metadata:
        nginx_file = destination / 'nginx-site'
        contents = nginx_file.read_text(encoding='utf-8')
        for directive, slot in (('ssl_certificate', 'site-certificate'), ('ssl_certificate_key', 'site-certificate-key')):
            contents, count = re.subn(rf'(?m)^([ \t]*{directive}[ \t]+)[^;\n]+;',
                                     lambda match: f'{match[1]}{FILES[slot]};', contents)
            if count != 1:
                raise BackupError('Не удалось восстановить ссылки на сертификат сайта-заглушки.')
        nginx_file.write_text(contents, encoding='utf-8')
    if 'collector-code' in metadata and any(not (destination / 'collector-code' / file).is_file()
                                            for file in ('collector.py', 'database.py', 'haproxy_stats.py', 'reports.py')):
        raise BackupError('В архиве неполный комплект файлов сборщика HAProxy.')
    return manifest, metadata


def set_service_state(unit, desired):
    current = unit_state(unit)
    if current['masked'] != desired['masked']:
        if desired['masked']:
            if current['active']:
                systemctl('stop', unit)
            systemctl('mask', unit)
            return
        systemctl('unmask', unit)
        systemctl('unmask', '--runtime', unit)
        current = unit_state(unit)
    if not current['present']:
        if desired['active'] or desired['enabled']:
            raise BackupError(f'После установки отсутствует служба {unit}.')
        return
    if current['enabled'] != desired['enabled']:
        systemctl('enable' if desired['enabled'] else 'disable', unit)
    if current['active'] != desired['active']:
        systemctl('start' if desired['active'] else 'stop', unit)


def stop_services(units):
    for unit in reversed(SERVICES):
        if unit in units and unit != 'cron.service' and unit_state(unit)['active']:
            systemctl('stop', unit)


def check_restore_targets():
    for slot, marker in (('nginx-site', '# RemnaSuper nginx'), ('nginx-acme', '# RemnaSuper ACME')):
        target = FILES[slot]
        if os.path.lexists(target) and (target.is_symlink() or not target.is_file() or
                                       marker not in target.read_text(encoding='utf-8').splitlines()):
            raise BackupError(f'Путь {target} занят чужой конфигурацией nginx.')
    if os.path.lexists(COLLECTOR_LINK):
        if not COLLECTOR_LINK.is_symlink() or COLLECTOR_LINK.readlink() not in (
                Path('/dev/null'), RELAY / 'systemd' / COLLECTOR):
            raise BackupError(f'Путь {COLLECTOR_LINK} занят другим unit systemd.')
    if RELAY.is_symlink():
        raise BackupError(f'Небезопасный каталог {RELAY}.')


def prepare_runtime(manifest, staged):
    collector = manifest['services'].get(COLLECTOR)
    if collector and collector['present'] and not collector['masked']:
        if not (RELAY / 'collector/collector.py').is_file() or not (RELAY / 'systemd' / COLLECTOR).is_file():
            raise BackupError('В установленном RemnaSuper отсутствуют файлы сборщика HAProxy.')
        for name in ('database', 'logs'):
            (RELAY / name).mkdir(mode=0o700, exist_ok=True)
        runtime = RELAY / 'run'
        if runtime.is_symlink():
            raise BackupError(f'Небезопасный каталог {runtime}.')
        runtime.mkdir(mode=0o700, exist_ok=True)
        socket = run('/usr/bin/python3', '-B', str(RELAY / 'collector/collector.py'),
                     'socket-path', text=True, stdout=subprocess.PIPE).stdout.strip()
        socket_dir = Path(socket).parent
        if socket_dir.resolve() != socket_dir or (socket_dir != runtime and runtime not in socket_dir.parents):
            raise BackupError('Путь Stats Socket выходит за каталог сборщика.')
        socket_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        user = run('systemctl', 'show', '-p', 'User', '--value', 'haproxy.service',
                   text=True, stdout=subprocess.PIPE).stdout.strip()
        group = run('systemctl', 'show', '-p', 'Group', '--value', 'haproxy.service',
                    text=True, stdout=subprocess.PIPE).stdout.strip()
        if user not in ('', '0', 'root'):
            account = pwd.getpwuid(int(user)) if user.isdecimal() else pwd.getpwnam(user)
            gid = (int(group) if group.isdecimal() else grp.getgrnam(group).gr_gid) if group else account.pw_gid
            for directory in dict.fromkeys((RELAY, runtime, socket_dir)):
                os.chown(directory, -1, gid)
                directory.chmod(0o710 if directory == RELAY else 0o770)

    site = staged / 'nginx-site'
    if site.is_file():
        match = re.search(r'(?m)^\s*listen\s+unix:(/[^;\s]+)', site.read_text(encoding='utf-8'))
        if not match:
            raise BackupError('Не найден локальный сокет сайта-заглушки.')
        socket = Path(match[1])
        if socket.parent.resolve() != socket.parent:
            raise BackupError('Некорректный путь сокета сайта-заглушки.')
        socket.parent.mkdir(mode=0o755, parents=True, exist_ok=True)


def restore_archive(source, scratch):
    with source.open('rb') as contents:
        encrypted = contents.read(2) != b'\x1f\x8b'
    if encrypted:
        password = getpass.getpass('Пароль зашифрованного бекапа: ')
        if not password:
            return
        require_packages('gnupg')
        archive_path = scratch / 'decrypted.tar.gz'
        gpg_file(source.resolve(), archive_path, password, False, scratch)
    else:
        archive_path = source

    staged = scratch / 'data'
    staged.mkdir(mode=0o700)
    try:
        manifest, metadata = unpack_archive(archive_path, staged)
    except EOFError as exc:
        raise BackupError('Файл бекапа обрывается до конца архива.') from exc
    check_restore_targets()
    incoming = manifest['services']
    affected = set(relay_services()) | set(incoming)
    before = {unit: unit_state(unit) for unit in affected}
    timer_before = unit_state(TIMER)
    desired = {**before, **incoming}
    collector = incoming.get(COLLECTOR)
    if COLLECTOR in affected and not collector:
        desired[COLLECTOR] = dict.fromkeys(('active', 'enabled', 'masked', 'present'), False)
    if 'nginx-site' in metadata and 'nginx.service' not in incoming:
        raise BackupError('В архиве нет состояния nginx для сайта-заглушки.')
    if collector and collector['present'] and not {'collector-config', 'collector-code', 'collector-definition'} <= metadata.keys():
        raise BackupError('В архиве отсутствуют файлы или настройки сборщика HAProxy.')

    packages = ['haproxy', 'tzdata']
    if 'nginx.service' in incoming:
        packages += ['nginx', 'openssl', 'ca-certificates']
    if 'cron.service' in incoming:
        packages.append('cron')
    if manifest['settings']['telegram']:
        packages += ['curl', 'gnupg']

    changes = FileChanges()
    old_code = None
    collector_path = RELAY / 'collector'
    if collector_path.is_symlink() and re.fullmatch(r'code\.[A-Za-z0-9]{8}', str(collector_path.readlink())):
        old_code = RELAY / collector_path.readlink()
    try:
        require_packages(*packages)
        for unit in (TIMER, SERVICE):
            if unit_state(unit)['present']:
                systemctl('stop', unit)
        stop_services(affected)
        if COLLECTOR in affected and unit_state(COLLECTOR)['enabled']:
            systemctl('disable', COLLECTOR)
        collector_target = None
        if collector and collector['present']:
            collector_target = '/dev/null' if collector['masked'] else RELAY / 'systemd' / COLLECTOR
        changes.replace(COLLECTOR_LINK, link=collector_target)
        for slot, target in PATHS.items():
            if slot == 'collector-code' and slot in metadata:
                code = RELAY / ('code.' + secrets.token_hex(4))
                if os.path.lexists(code):
                    raise BackupError('Не удалось выделить новый каталог кода сборщика.')
                changes.replace(code, staged / slot, metadata[slot])
                changes.replace(target, link=code.name)
                continue
            if slot in metadata:
                changes.replace(target, staged / slot, metadata[slot])
            else:
                changes.replace(target)
        if manifest['nginx_default_disabled'] and not before.get('nginx.service', {}).get('present'):
            changes.replace(NGINX_DEFAULT, link='/dev/null')

        systemctl('daemon-reload')
        prepare_runtime(manifest, staged)
        run('/usr/sbin/haproxy', '-c', '-f', str(HAPROXY_CONFIG), cwd='/')
        if 'nginx.service' in affected:
            run('/usr/sbin/nginx', '-t')
        for unit in SERVICES:
            if unit in affected:
                set_service_state(unit, desired[unit])
        if collector and collector['active'] and not desired['haproxy.service']['active']:
            set_service_state('haproxy.service', desired['haproxy.service'])
        for unit in affected:
            if unit_state(unit)['active'] != desired[unit]['active']:
                raise BackupError(f'Не удалось восстановить состояние службы {unit}.')
        if collector and collector['active'] and desired['haproxy.service']['active']:
            run('/usr/bin/python3', '-B', str(RELAY / 'collector/collector.py'), 'probe')
        apply_schedule(changes, manifest['settings'], scratch, manifest['timer'])
    except BaseException:
        try:
            stop_services(affected)
        except (BackupError, OSError, subprocess.CalledProcessError):
            print('Не удалось остановить службы перед откатом.', file=sys.stderr)
        try:
            undo_timer_enable(timer_before)
            if COLLECTOR in affected and not before[COLLECTOR]['enabled'] and unit_state(COLLECTOR)['enabled']:
                systemctl('disable', COLLECTOR)
        except (BackupError, OSError, subprocess.CalledProcessError):
            print('Не удалось отключить новые unit перед откатом.', file=sys.stderr)
        changes.finish(rollback=True)
        try:
            restore_timer_state(timer_before)
        except (OSError, subprocess.CalledProcessError):
            print('Не удалось вернуть прежнее расписание бекапов.', file=sys.stderr)
        for unit in SERVICES:
            if unit in affected:
                try:
                    set_service_state(unit, before[unit])
                except (BackupError, OSError, subprocess.CalledProcessError):
                    print(f'Не удалось вернуть прежнее состояние {unit}.', file=sys.stderr)
        raise
    changes.finish()
    if old_code is not None and old_code.is_dir() and not old_code.is_symlink():
        try:
            shutil.rmtree(old_code)
        except OSError:
            print(f'Не удалось удалить старый каталог сборщика {old_code}.', file=sys.stderr)
    print('Данные релея, настройки бекапов и состояние служб восстановлены.')


def interrupt(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description='Бекапы релея RemnaSuper')
    parser.add_argument('action', choices=('status', 'schedule', 'retention', 'telegram', 'disable-reports', 'create', 'restore'))
    parser.add_argument('value', nargs='?')
    args = parser.parse_args()
    signal.signal(signal.SIGHUP, interrupt)
    signal.signal(signal.SIGTERM, interrupt)
    try:
        if args.action == 'status':
            settings = load_settings()
            telegram = settings['telegram']
            timer = unit_state(TIMER) if settings['scheduled'] else {'active': False}
            status = 'работают' if timer['active'] else 'таймер остановлен' if settings['scheduled'] else 'не настроены'
            destination = telegram['chat'] if telegram else 'отчёты отключены'
            if telegram and telegram['topic'] is not None:
                destination += f' · тема {telegram["topic"]}'
            print(status, settings['period'], settings['retention'], len(archive_files()), destination, sep='\t')
            return 0

        if args.action == 'create':
            prepare_storage()
            with tempfile.TemporaryDirectory(prefix='.create-', dir=BACKUPS) as directory:
                scratch = Path(directory)
                with relay_lock(wait=True):
                    settings = load_settings()
                    archive = create_archive(settings, scratch)
                    telegram = settings['telegram']
                    if telegram:
                        attachment = scratch / (archive.name + '.gpg')
                        gpg_file(archive, attachment, telegram['password'], True, scratch)
                if telegram:
                    send_archive(attachment, telegram)
            return 0

        with relay_lock():
            prepare_storage()
            if args.action == 'restore':
                source = Path(args.value or '')
                if not source.is_absolute() or not source.is_file():
                    raise BackupError('Укажите полный путь к существующему архиву.')
                with tempfile.TemporaryDirectory(prefix='.restore-', dir=BACKUPS) as directory:
                    restore_archive(source, Path(directory))
                return 0

            settings = load_settings()
            if args.action == 'schedule':
                settings.update(period=int(args.value), scheduled=True)
                change_schedule(settings)
            elif args.action == 'retention':
                settings['retention'] = int(args.value)
                store_settings(settings)
                prune_archives(settings['retention'])
                print('Лимит локальных бекапов сохранён.')
            elif args.action == 'telegram':
                configure_telegram(settings)
            elif args.action == 'disable-reports':
                settings['telegram'] = None
                store_settings(settings)
                print('Отчёты в Telegram отключены.')
        return 0
    except (KeyboardInterrupt, EOFError):
        print('\nДействие прервано.', file=sys.stderr)
        return 130
    except subprocess.CalledProcessError as exc:
        print(f'Ошибка команды {Path(exc.cmd[0]).name} (код {exc.returncode}).', file=sys.stderr)
        return 1
    except (BackupError, OSError, ValueError, sqlite3.Error, tarfile.TarError) as exc:
        print(f'Бекапы релея — {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
