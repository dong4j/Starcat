"""对已验哈希的官方 App Server 包做无宿主协议检查；唯一可连接端点是本次合成 Responses 服务。"""
import asyncio
import json
import os
from pathlib import Path
import shutil
import signal
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread


class FixtureResponses(BaseHTTPRequestHandler):
    """不接收个人凭据，只回放一段确定的文本；第一个 turn 由客户端立即取消。"""

    def log_message(self, *args):
        pass

    def do_POST(self):
        print('fixture received', self.path, flush=True)
        req = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.tools = [t.get('name', t['type']) for t in req.get('tools', [])]
        item = dict(type='message', id='msg_fixture', role='assistant', content=[])
        events = [('response.created', {'response': {'id': 'resp_fixture'}}),
                  ('response.output_item.added', {'item': item}),
                  ('response.output_text.delta', {'delta': 'fixture ok'}),
                  ('response.output_item.done', {'item': dict(item, content=[{'type': 'output_text', 'text': 'fixture ok'}])}),
                  ('response.completed', {'response': {'id': 'resp_fixture', 'usage': {'input_tokens': 4, 'output_tokens': 2, 'total_tokens': 6}}})]
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        try:
            for event, payload in events:
                self.wfile.write(('data: ' + json.dumps(dict(type=event, **payload)) + '\n\n').encode())
        except BrokenPipeError:
            pass


async def probe(root, asset, server):
    """按 Starcat 的顺序协商，再分别检查已完成和已中断的 turn；只回收自己创建的进程组。"""
    package = root / 'package'
    shutil.copytree(asset, package, symlinks=True)
    cwd, home = root / 'workspace', root / 'home'
    cwd.mkdir(); home.mkdir()
    port = server.server_port
    (home / 'config.toml').write_text(f'model_provider="fixture"\nmodel="fixture"\n[model_providers.fixture]\nname="fixture"\nbase_url="http://127.0.0.1:{port}/v1"\nwire_api="responses"\nrequest_max_retries=0\nstream_max_retries=0\n')
    profile = Path(__file__).with_name('component-fixture.sb').read_text() + f'\n(allow network-outbound (remote tcp "localhost:{port}"))'
    proc = await asyncio.create_subprocess_exec('/usr/bin/sandbox-exec', '-D', f'ROOT={root}', '-p', profile,
        str(package / 'bin/codex-app-server'), '--listen', 'stdio://', stdin=-1, stdout=-1, stderr=None,
        cwd=cwd, env={'PATH': '/usr/bin:/bin', 'HOME': str(home), 'CODEX_HOME': str(home), 'TMPDIR': str(root), 'NO_PROXY': '127.0.0.1,localhost'}, start_new_session=True)

    async def exchange(id, method, params):
        proc.stdin.write((json.dumps(dict(jsonrpc='2.0', id=id, method=method, params=params))+'\n').encode())
        await proc.stdin.drain()
        return await receive(lambda msg: msg.get('id') == id)

    async def receive(matches):
        while line := await proc.stdout.readline():
            msg = json.loads(line)
            if msg.get('method') in ('error', 'configWarning'):
                print(msg['method'], msg.get('params'), flush=True)
            if matches(msg):
                if 'error' in msg:
                    raise RuntimeError(msg['error'])
                return msg.get('result', msg.get('params', {}))
        raise RuntimeError(f'App Server exited: {await proc.wait()}')

    try:
        info = await exchange(1, 'initialize', {'clientInfo': {'name': 'starcat_fixture', 'version': '1'}, 'capabilities': {'experimentalApi': True}})
        print('initialize', info.get('userAgent'), flush=True)
        proc.stdin.write(b'{"jsonrpc":"2.0","method":"initialized"}\n')
        await exchange(2, 'config/read', {'cwd': str(cwd), 'includeLayers': True})
        await exchange(3, 'model/list', {})
        result = await exchange(4, 'thread/start', {'cwd': str(cwd), 'approvalPolicy': 'never', 'sandbox': 'read-only', 'ephemeral': True,
            'developerInstructions': 'This is a Starcat read-only Agent Runtime. Do not modify files, run shell commands, spawn subagents, or request elevated permissions. Use only the supplied prompt context and Starcat dynamic tools.',
            'config': {'features': dict.fromkeys(('plugins','hooks','plugin_hooks','apps','enable_mcp_apps'), False), 'mcp_servers': {}},
            'dynamicTools': [{'type':'function','name':'fixture_read','description':'read fixture','inputSchema':{'type':'object','properties':{}}}]})
        assert result.get('modelProvider') == 'fixture', result.get('modelProvider')
        tid = result['thread']['id']
        print('model/list, config/read, thread/start passed', flush=True)
        turn = {'threadId': tid, 'input': [{'type': 'text', 'text': 'fixture'}], 'summary': 'detailed'}
        first = await exchange(5, 'turn/start', turn)
        await exchange(6, 'turn/interrupt', {'threadId': tid, 'turnId': first['turn']['id']})
        stopped = await receive(lambda m: m.get('method') == 'turn/completed')
        assert stopped['turn']['status'] == 'interrupted', stopped['turn']['status']
        print('interrupt passed', flush=True)
        await exchange(7, 'turn/start', turn)
        done = await receive(lambda m: m.get('method') == 'turn/completed')
        assert done['turn']['status'] == 'completed', done['turn'].get('error')
        print('completed; tools offered to model:', server.tools, flush=True)
        # 模型可见工具的证据与能否实际执行分开判定；不调用任何越界工具。
        if set(server.tools) != {'fixture_read'}:
            raise RuntimeError(f'仅允许 fixture_read，实际额外公布 {sorted(set(server.tools) - {"fixture_read"})}')
    finally:
        if proc.returncode is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                await asyncio.wait_for(proc.wait(), 4)
            except asyncio.TimeoutError:
                os.killpg(proc.pid, signal.SIGKILL)
                await proc.wait()


if __name__ == '__main__':
    asset = Path(os.environ['STARCAT_CODEX_FIXTURE_PACKAGE']).resolve(strict=True)
    with tempfile.TemporaryDirectory(dir='/private/tmp') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), FixtureResponses) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(asyncio.wait_for(probe(Path(tmp), asset, server), 40))
        finally:
            server.shutdown()
