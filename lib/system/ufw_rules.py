import gettext
import hashlib
import ipaddress
import json
import os
import sys

from ufw.common import UFWError
from ufw.frontend import UFWFrontend, parse_command
from ufw.util import create_lock, hex_encode, release_lock


class RuleError(Exception):
    pass


def safe_text(value):
    return "".join(char if char.isprintable() else " " for char in value)


def numbered_rules(rules):
    groups = {}
    for number, rule in enumerate(rules, 1):
        key = rule.get_app_tuple() or number
        groups.setdefault(key, []).append(rule)
    return list(groups.values())


def rule_endpoint(address, port, app, port_protocol, address_protocol, interface):
    network = ipaddress.ip_network(address, strict=False)
    fields = [address] if network.prefixlen else []
    if app:
        fields.append(app)
    elif port != "any":
        fields.append(port if port_protocol == "any" else f"{port}/{port_protocol}")
    elif address_protocol:
        fields = [f"{address if fields else 'Anywhere'}/{address_protocol}"]
    if not fields:
        fields.append("Anywhere")
    if network.version == 6 and not network.prefixlen:
        fields.append("(v6)")
    if interface:
        fields.append(f"on {interface}")
    return " ".join(fields)


def show_rules(active, groups):
    print("UFW активен" if active else "UFW неактивен · сохранённые правила")
    if not groups:
        print("Пользовательских правил нет.")
        return

    rows = [
        ("", "To", "Action", "From", "COMMENT"),
        ("", "--", "------", "----", "-------"),
    ]
    for number, (rule, *_) in enumerate(groups, 1):
        incoming = rule.interface_in if not rule.forward else rule.interface_out
        outgoing = rule.interface_out if not rule.forward else rule.interface_in
        protocol = "any" if rule.dapp or rule.sapp else rule.protocol
        address_protocol = protocol if protocol != "any" and rule.dport == rule.sport == "any" else ""
        destination = rule_endpoint(rule.dst, rule.dport, rule.dapp, protocol, address_protocol, incoming)
        source = rule_endpoint(rule.src, rule.sport, rule.sapp, protocol, address_protocol, outgoing)
        direction = "FWD" if rule.forward else rule.direction.upper()
        action = f"{rule.action.upper()} {direction}"
        if rule.logtype:
            source += f" ({rule.logtype})"
        comment = rule.get_comment() if rule.comment else ""
        rows.append((f"[{number:2}]", destination, action, source, comment))

    number_width, destination_width, action_width, source_width = (
        max(minimum, max(map(len, column)))
        for minimum, column in zip((4, 26, 11, 4), zip(*rows))
    )
    print()
    for number, destination, action, source, comment in rows:
        line = (
            f"{number:{number_width}} {destination:{destination_width}} "
            f"{action:{action_width}} {source:{source_width}}  {comment}"
        )
        print(safe_text(line).rstrip())


def port_matches(specification, port):
    if specification == "any":
        return True
    for entry in specification.split(","):
        first, _, last = entry.partition(":")
        if int(first) <= port <= int(last or first):
            return True
    return False


def is_incoming_tcp(rule):
    return not rule.forward and rule.direction == "in" and rule.protocol in ("tcp", "any")


def is_explicit_ssh_rule(rule, ports):
    return is_incoming_tcp(rule) and (
        rule.dapp.casefold() == "openssh"
        or (rule.dport != "any" and any(port_matches(rule.dport, port) for port in ports))
    )


def ssh_session():
    connection = os.environ.get("SSH_CONNECTION")
    if not connection:
        return None
    try:
        client, client_port, server, server_port = connection.split()
        return ipaddress.ip_address(client), int(client_port), ipaddress.ip_address(server), int(server_port)
    except ValueError as exc:
        raise RuleError("Не удалось определить параметры текущего SSH-сеанса.") from exc


def permits_ssh_session(rules, session):
    client, client_port, server, server_port = session
    for rule in rules:
        if not is_incoming_tcp(rule) or rule.v6 != (server.version == 6):
            continue
        if (
            client not in ipaddress.ip_network(rule.src, strict=False)
            or server not in ipaddress.ip_network(rule.dst, strict=False)
        ):
            continue
        if not port_matches(rule.sport, client_port) or not port_matches(rule.dport, server_port):
            continue
        if rule.action in ("allow", "limit"):
            if not rule.interface_in and rule.sport == "any":
                return True
        else:
            return False
    return False


def cleanup_plan(rules, groups, port_list, active):
    ports = {int(port) for port in port_list.split()}
    session = ssh_session()
    if session:
        ports.add(session[3])

    protected = set()
    remove = []
    for number, group in enumerate(groups, 1):
        if any(is_explicit_ssh_rule(rule, ports) for rule in group):
            protected.update(map(id, group))
        else:
            remove.append(number)
    if not remove:
        return remove, ports
    if not ports:
        raise RuleError("Не удалось определить порт SSH. Массовое удаление отменено.")

    remaining = [rule for rule in rules if id(rule) in protected]
    for port in sorted(ports):
        if not any(
            is_incoming_tcp(rule) and rule.action in ("allow", "limit")
            and rule.dport != "any" and port_matches(rule.dport, port)
            for rule in remaining
        ):
            raise RuleError(f"Для порта SSH {port}/tcp нет отдельного разрешающего правила UFW.")
    if active and session and not permits_ssh_session(remaining, session):
        raise RuleError("Не удалось подтвердить доступ для текущего SSH-сеанса по сохраняемым правилам UFW.")
    return remove, ports


def validated_address(address):
    if address == "any":
        return address
    try:
        if "%" in address:
            raise ValueError
        if "/" in address:
            return str(ipaddress.ip_network(address, strict=False))
        return str(ipaddress.ip_address(address))
    except ValueError as exc:
        raise RuleError("Введите корректный IP-адрес, подсеть CIDR или any.") from exc


def add_rule(frontend, port, protocol, address, comment):
    command = ["ufw", "allow", "in", "proto", protocol, "from", validated_address(address), "to", "any", "port", port]
    parsed = parse_command(command)
    rule = parsed.data["rule"]
    rule.set_comment(hex_encode(comment))
    frontend.do_action(parsed.action, rule, parsed.data["iptype"])
    return "Входящее разрешение сохранено в UFW."


def delete_rules(frontend, numbers):
    count = len(numbered_rules(frontend.backend.get_rules()))
    for deleted, number in enumerate(reversed(numbers)):
        try:
            frontend.delete_rule(number, force=True)
            if len(numbered_rules(frontend.backend.get_rules())) != count - deleted - 1:
                raise RuleError("Число правил не изменилось ожидаемым образом.")
        except (OSError, UFWError, RuleError, SystemExit) as exc:
            detail = safe_text(str(exc)) if not isinstance(exc, SystemExit) else ""
            raise RuleError(f"Ошибка при удалении правила №{number}. Удалено правил: {deleted}. {detail}".rstrip()) from exc


def apply_ufw_operation(operation, args):
    if operation == "validate-address":
        validated_address(args[0])
        return

    lock = create_lock()
    try:
        frontend = UFWFrontend(False)
        if operation == "add":
            print(add_rule(frontend, *args))
            return

        status = frontend.get_status().partition("\n")[0]
        if status not in ("Status: active", "Status: inactive"):
            raise RuleError("Не удалось определить состояние UFW.")
        active = status == "Status: active"
        rules = frontend.backend.get_rules()
        groups = numbered_rules(rules)
        data = json.dumps([status, [vars(rule) for rule in rules]], sort_keys=True)
        snapshot = hashlib.sha256(data.encode()).hexdigest()

        if operation == "show":
            print(snapshot)
            show_rules(active, groups)
            return
        if args[0] != snapshot:
            raise RuleError("Состояние или правила UFW изменились. Откройте действие заново.")
        if operation == "delete":
            number = int(args[1])
            if not 1 <= number <= len(groups):
                raise RuleError("Выбранное правило UFW не найдено.")
            delete_rules(frontend, [number])
            print(f"Правило UFW №{number} удалено.")
            return

        numbers, ports = cleanup_plan(rules, groups, args[1], active)
        if operation == "plan":
            print(len(numbers), ", ".join(map(str, sorted(ports))))
        elif operation == "cleanup":
            delete_rules(frontend, numbers)
            print(f"Удалено правил UFW: {len(numbers)}.")
    finally:
        release_lock(lock)


def run_ufw_command(operation, *args):
    gettext.NullTranslations().install()
    try:
        apply_ufw_operation(operation, args)
    except (OSError, RuleError, UFWError, ValueError) as error:
        print(safe_text(str(error)), file=sys.stderr)
        return 1
    return 0
