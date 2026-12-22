#!/usr/bin/env python3
"""One SSH invocation per command. Never retry a task after a lost reply."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys


def _config():
    path = Path(os.environ.get('SKYDIVE_MCP_CONFIG', Path.home() / '.config' / 'skydive-mcp.json'))
    data = json.loads(path.read_text()) if path.is_file() else {}
    if not isinstance(data, dict):
        raise ValueError('Skydive MCP config must be a JSON object')
    target = os.environ.get('SKYDIVE_SSH_TARGET') or data.get('ssh_target') or 'macmini'
    program = (
        os.environ.get('SKYDIVE_MAC_PROGRAM')
        or data.get('program')
        or 'exec "$HOME/.local/bin/skydive-mac-cli" --json '
    )
    if not isinstance(target, str) or not target.strip() or not isinstance(program, str):
        raise ValueError('Invalid Skydive SSH configuration')
    return target, program


SSH_TARGET, PROGRAM = _config()
SSH = ('ssh', '-T', '-oBatchMode=yes', '-oStrictHostKeyChecking=yes',
       '-oConnectTimeout=8', '-oServerAliveInterval=10', '-oServerAliveCountMax=2',
       SSH_TARGET)
FLAGS = {'check': '--check', 'setup': '--setup', 'title': '--title --keep-open --timeout 180 -',
         'warm': '--title --keep-open --no-activate --timeout 180 -', 'panel': '--panel --timeout 180 -'}


def read_task(parser, limit):
    data = sys.stdin.buffer.read(limit + 1)
    try:
        text = data.decode('utf-8') if len(data) <= limit else ''
    except UnicodeDecodeError:
        parser.error('expected UTF-8 input')
    if not text.strip() or '\0' in text:
        parser.error(f'expected one nonempty UTF-8 task, at most {limit} bytes')
    return text


def unique_fields(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate receipt field')
    return result


def receipt(raw, code, task):
    if code < 0 or code == 255:
        raise ValueError('SSH did not confirm remote exit')
    obj = json.loads(raw, object_pairs_hook=unique_fields)
    if not isinstance(obj, dict) or not isinstance(obj.get('submitted'), bool):
        raise ValueError('invalid envelope')
    if type(obj.get('ok')) is not bool or obj['ok'] != (code == 0):
        raise ValueError('exit mismatch')
    if 'code' in obj and (type(obj['code']) is not int or obj['code'] != code):
        raise ValueError('CLI code mismatch')
    if obj['ok']:
        if 'kind' in obj or 'error' in obj:
            raise ValueError('contradictory success')
    elif 'code' not in obj or not isinstance(obj.get('kind'), str) or not obj['kind'].strip():
        raise ValueError('incomplete failure')
    if not task and obj['submitted']:
        raise ValueError('unexpected submission')
    if obj['ok'] and task and (not obj['submitted'] or obj.get('stop_state') != 'idle'
                              or not isinstance(obj.get('answer'), str)):
        raise ValueError('unconfirmed task')
    if obj['ok'] and not task and (obj['submitted'] or obj.get('ready') is not True):
        raise ValueError('not ready')
    fields = ('ok', 'code', 'kind', 'elapsed_ms', 'mode', 'submitted', 'stop_state',
              'launch_attempts', 'retry_attempts', 'ready', 'composer_warm', 'title_available', 'launched', 'version')
    result = {k: obj[k] for k in fields if k in obj}
    for field in ('ready', 'composer_warm', 'title_available', 'launched'):
        if field in result and type(result[field]) is not bool:
            raise ValueError('invalid status flag')
    for field in ('elapsed_ms', 'launch_attempts', 'retry_attempts'):
        if field in result and (type(result[field]) is not int or result[field] < 0):
            raise ValueError('invalid counter')
    for field in ('kind', 'mode', 'version', 'stop_state'):
        if field in result and (not isinstance(result[field], str) or not result[field].isprintable()):
            raise ValueError('invalid metadata')
    if 'stop_state' in result and result['stop_state'] not in ('not-submitted', 'idle', 'stopped', 'unconfirmed'):
        raise ValueError('unknown stop state')
    result['verification'] = 'independent-check-required' if task else 'not-applicable'
    if obj.get('stop_state') == 'unconfirmed':
        result['verification'] = 'inspect-before-retry'
    if 'feedback' in obj:
        # Never infer feedback from generic CLI errors or a historical task.
        feedback = obj['feedback']
        if not (task and obj['submitted'] and not obj['ok'] and obj.get('mode') == 'title'
                and type(obj.get('code')) is int and obj['code'] == code
                and isinstance(feedback, dict) and set(feedback) == {'type', 'message', 'source'}
                and feedback['source'] == 'verified-title'):
            raise ValueError('invalid feedback envelope')
        kind, text = feedback['type'], feedback['message']
        settled = (code == 4 and obj.get('stop_state') == 'idle'
                   and kind in ('blocked', 'clarification') and obj.get('kind') == kind)
        uncertain = (code == 2 and obj.get('kind') == 'stop_unconfirmed'
                     and obj.get('stop_state') == 'unconfirmed'
                     and kind in ('answer', 'blocked', 'clarification'))
        if not ((settled or uncertain) and isinstance(text, str) and text.strip()
                and len(text.encode('utf-8')) <= 65536
                and not any(ord(c) < 32 and c not in '\t\r\n' for c in text)):
            raise ValueError('invalid feedback')
        result['feedback'] = feedback
    if task and obj['ok']:
        # json.loads accepts escaped unpaired surrogates; MCP requires UTF-8.
        obj['answer'].encode('utf-8')
        result['answer'] = obj['answer']
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=FLAGS)
    mode = parser.parse_args().mode
    task = mode not in ('check', 'setup')
    data = read_task(parser, 8192).encode('utf-8') if task else b''
    try:
        proc = subprocess.run([*SSH, PROGRAM + FLAGS[mode]], input=data,
                              stdout=subprocess.PIPE, timeout=270)
        result = receipt(proc.stdout, proc.returncode, task)
    except (OSError, subprocess.TimeoutExpired, ValueError, KeyboardInterrupt):
        result = {'ok': False, 'kind': 'transport-or-receipt', 'submitted': None,
                  'stop_state': 'unknown', 'verification': 'inspect-before-retry'}
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result['ok'] else 1


if __name__ == '__main__':
    sys.exit(main())
