"""Recover two lost replies using only a separately installed client and CLI."""
import io
import json
import runpy
import sys

client_source, executable, app = sys.argv[1:]
api = runpy.run_path(client_source)
Client, exchange = api["Client"], api["exchange"]


class WrongPeer:
    """Return one successful reply for the wrong generation."""

    def __init__(self):
        self.stdin = io.BytesIO()
        self.stdout = self

    def readline(self, limit):
        request = json.loads(self.stdin.getvalue())
        response = {key: request[key] for key in ("id", "v", "instance", "ticket")}
        response.update(generation="0"*32, ok={"dispatched":True})
        return json.dumps(response).encode()+b"\n"


def lose_response(process, request):
    # Close the reader before writing. Neither client can use a partial reply.
    process.stdout.close()
    process.stdin.write(json.dumps(request).encode()+b"\n")
    process.stdin.close()
    process.wait(timeout=12)


owner = Client(executable)
try:
    exchange(WrongPeer(), 2, owner.auth, "touch",
             {"instance":"1"*32, "generation":"2"*32}, ticket="3"*32)
except api["EngineError"] as error:
    assert str(error) == "wrong_binding"
else:
    raise AssertionError("accepted a receipt for a different generation")

build = owner.manage("inspect", args={"path":app})["build"]
launch = owner.reserve()
args = dict(path=app, build=build, name="recovery")
with owner.process("request") as proc:
    lose_response(proc, dict(v=1,id="start",cmd="launch",ticket=launch,auth=owner.auth,args=args))
successor = Client(executable, owner.auth)
receipt = successor.manage("operation",ticket=launch)
target = {k:receipt[k] for k in ("instance","generation")}
try:
    successor.wait(target, lambda r: r["health"]=="interactive", limit=120)
    duplicate = successor.manage("launch",ticket=launch,args=args)
    assert all(duplicate[k]==v for k,v in target.items())
    assert len(successor.manage("list")) == 1
    with successor.process("control") as proc:
        def call(cmd):
            return exchange(proc, 2, successor.auth, cmd, target)

        assert call("hello")["build"] == build
        tree, _ = api["observe_marker"](call,api["initial_tree"](call),"0")
        x,y = api["center"](api["node"](tree,"increment"))
        point = dict(x=x,y=y,revision=tree["geometry"]["revision"])
        tap = successor.reserve()
        lose_response(proc, dict(v=2,id="tap",cmd="touch",ticket=tap,auth=owner.auth,
                                 args=point,**target))
    fresh = Client(executable,owner.auth)
    assert fresh.manage("operation",ticket=tap)["state"] == "complete"
    with fresh.process("control") as proc:
        def read(cmd):
            return exchange(proc, 2, fresh.auth, cmd, target)

        assert read("hello")["generation"] == target["generation"]
        assert exchange(proc,2,fresh.auth,"touch",target,point,tap)["state"] == "complete"
        api["observe_marker"](read,read("tree"),"1")
finally:
    successor.close(target)
print("Recovered one launch and one tap after losing both replies")
