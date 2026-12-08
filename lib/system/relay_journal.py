import curses
import os
import signal
import subprocess
import sys
from collections import deque
from unicodedata import combining, east_asian_width


HISTORY_LIMIT = 2000


def fit_columns(text, width):
    used = 0
    for index, char in enumerate(text):
        columns = 0 if combining(char) else 2 if east_asian_width(char) in ('F', 'W') else 1
        if used + columns > width:
            return text[:index], used
        used += columns
    return text, used


def draw(screen, matches, query, scrollback, column):
    rows, cols = screen.getmaxyx()
    screen.erase()
    if rows < 3 or cols < 2:
        screen.refresh()
        return

    width = cols - 1
    screen.addstr(0, 0, fit_columns('Логи HAProxy · PgUp/PgDn, ←/→ · Ctrl+C — выход', width)[0])
    end = len(matches) - scrollback
    for row, line in enumerate(matches[max(0, end - (rows - 2)):end], start=1):
        screen.addstr(row, 0, fit_columns(line[column:], width)[0])
    if not matches:
        message = 'Нет совпадений.' if query else 'Ожидание записей журнала.'
        screen.addstr(1, 0, fit_columns(message, width)[0])

    prompt = 'Фильтр (Ctrl+U — очистить) › '
    if width < len(prompt) + 16:
        prompt = 'Фильтр › '
    visible_query, _ = fit_columns(query[::-1], max(0, width - len(prompt)))
    text, cursor = fit_columns(prompt + visible_query[::-1], width)
    screen.addstr(rows - 1, 0, text)
    screen.move(rows - 1, cursor)
    screen.refresh()


def follow(screen, journal):
    history = deque(maxlen=HISTORY_LIMIT)
    pending = b''
    matches = []
    query = ''
    scrollback = column = 0
    redraw = True
    screen.timeout(60)

    while True:
        page = max(1, screen.getmaxyx()[0] - 2)
        try:
            key = screen.get_wch()
        except curses.error:
            key = None

        previous_query = query
        if key in (curses.KEY_BACKSPACE, '\b', '\x7f'):
            query = query[:-1]
        elif key == '\x15':
            query = ''
        elif key == curses.KEY_PPAGE:
            scrollback += page
        elif key == curses.KEY_NPAGE:
            scrollback = max(0, scrollback - page)
        elif key == curses.KEY_LEFT:
            column = max(0, column - 16)
        elif key == curses.KEY_RIGHT:
            column = min(column + 16, max((len(line) - 1 for line in matches), default=0))
        elif isinstance(key, str) and key.isprintable():
            query += key

        if query != previous_query:
            scrollback = column = 0
        term = query.casefold()

        try:
            chunk = os.read(journal.stdout.fileno(), 65536)
        except BlockingIOError:
            chunk = None
        if chunk == b'':
            return
        if chunk:
            lines = (pending + chunk).split(b'\n')
            pending = lines.pop()
            for raw_line in lines:
                decoded = raw_line.decode('utf-8', errors='replace').expandtabs(4)
                line = ''.join(char if char.isprintable() else ' ' for char in decoded)
                folded = line.casefold()
                history.append((line, folded))
                if scrollback and term in folded:
                    scrollback += 1

        if chunk or query != previous_query:
            matches = [line for line, folded in history if term in folded]
        scrollback = min(scrollback, max(0, len(matches) - page))
        if redraw or chunk or key is not None:
            draw(screen, matches, query, scrollback, column)
            redraw = False


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


def main():
    signal.signal(signal.SIGHUP, interrupt)
    signal.signal(signal.SIGTERM, interrupt)
    command = ['journalctl', '-u', 'haproxy.service', '--follow', '--no-pager',
               f'--lines={HISTORY_LIMIT}', '--output=short-iso']
    try:
        with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, start_new_session=True) as journal:
            try:
                os.set_blocking(journal.stdout.fileno(), False)
                curses.wrapper(follow, journal)
                status = journal.wait()
                if status:
                    print(journal.stderr.read().decode('utf-8', errors='replace').strip(), file=sys.stderr)
                return 1
            finally:
                if journal.poll() is None:
                    journal.terminate()
                    try:
                        journal.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        journal.kill()
    except KeyboardInterrupt:
        return 0
    except (OSError, curses.error) as exc:
        print(exc, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
