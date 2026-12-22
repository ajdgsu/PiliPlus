"""One-shot SDK client for verifying the actual project stdio entry."""
import argparse
from contextlib import asynccontextmanager
from datetime import timedelta
import json
from pathlib import Path
import sys

import anyio
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from run import read_task

ROOT = Path(__file__).resolve().parents[2]


def _expand(value):
    return value.replace('${CLAUDE_PROJECT_DIR}', str(ROOT))


@asynccontextmanager
async def connect():
    config = json.loads((ROOT / '.mcp.json').read_text())['mcpServers']['skydive']
    params = StdioServerParameters(
        command=_expand(config['command']), args=[_expand(a) for a in config['args']], cwd=ROOT)
    async with stdio_client(params) as streams, ClientSession(*streams) as session:
        info = await session.initialize()
        if info.serverInfo.name != 'skydive':
            raise RuntimeError('unexpected server')
        yield session


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['check', 'title', 'warm'])
    mode = parser.parse_args().mode
    tool, args = 'skydive_status', {}
    if mode != 'check':
        tool = 'skydive_task'
        args = {'task': read_task(parser, 7600), 'warmOnly': mode == 'warm'}
    async with connect() as session:
        result = await session.call_tool(tool, args, read_timeout_seconds=timedelta(seconds=285))
        print(result.content[0].text)
        return int(result.isError)


if __name__ == '__main__':
    sys.exit(anyio.run(main))
