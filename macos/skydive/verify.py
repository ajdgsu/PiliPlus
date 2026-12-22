"""Post-task inventory only. Never feed results to the operator."""
import json
from pathlib import Path
import subprocess
import sys
from run import SSH

base = Path(__file__).resolve().parents[2] / 'macos-benchmark/results/native-6hw'
manifest = json.loads((base / 'baseline.sha256.json').read_text())
task = sys.argv[1]
inputs = {k: v for k, v in manifest.items() if k.split('/')[0] == task}
if not inputs:
    raise SystemExit('unknown task')
folder_name = sys.argv[2] if len(sys.argv) == 3 else 'exam1'
if folder_name not in ('exam1','exam2','exam3'):
    raise SystemExit('unknown round')
probe = '''
import json, hashlib, subprocess, os, pathlib
root = pathlib.Path.home() / 'skydive-0f0' / folder_name
folder = root / task
assert folder.resolve() == folder
files = {}
for p in folder.rglob('*'):
    assert not p.is_symlink()
    if p.is_file(): files[str(p.relative_to(root))] = hashlib.sha256(p.read_bytes()).hexdigest()
windows = {}
for app in ['finder','TextEdit','Preview','QuickTimePlayerX']:
    r = subprocess.run(['/usr/local/bin/peekaboo','window','list','--app','com.apple.'+app,'--json'],capture_output=True,timeout=10)
    j = json.loads(r.stdout)
    if not j['success']:
        windows[app] = j['error']['code']
        continue
    windows[app] = [[w['window_id'], w.get('is_key'), w.get('window_title') if w.get('window_title') in names else None,w.get('bounds') if task=='T07' else None] for w in j['data']['windows'] if w.get('is_on_screen') or w.get('is_key')]
print(json.dumps([files,windows]))
'''
names = {part for name in inputs for part in name.split('/')}
names.update(['lantern-revised.rtf','field-reordered.pdf','dispatch-8842.txt','brief-verified.txt'])
raw = subprocess.check_output([*SSH, '/usr/bin/python3 -I -'],input=f'folder_name={folder_name!r}\ntask={task!r}\nnames={names!r}\n'+probe,text=True)
files, windows = json.loads(raw)
print('changed/missing', [k for k,v in inputs.items() if files.get(k)!=v])
for k,v in files.items():
    if k not in inputs:
        print('added',k,'same bytes as',[name for name,digest in inputs.items() if digest==v])
print(windows)
