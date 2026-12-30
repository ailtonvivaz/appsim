"""Fixed CLI transcripts, failure behavior and negative build inputs."""
import json
import os
import shutil
import socket
import subprocess
import time
import unittest

from lifecycle import CLI, EngineCase, EngineError, node


class Contract(EngineCase):
    def raw(self,data,code,mode="request"):
        reply=subprocess.run([CLI,mode],input=data,capture_output=True,timeout=8)
        self.assertEqual(reply.returncode,code)
        self.assertEqual(reply.stderr,b"")
        self.assertEqual(len(reply.stdout.splitlines()),1)
        return json.loads(reply.stdout)

    def test_major_version_framing_and_exit_codes(self):
        auth=json.loads(subprocess.check_output([CLI,"credentials"]))["auth"]
        self.assertRegex(auth,r"^[0-9a-f]{64}$")
        def submit(code,**fields):
            req={"v":1,"id":"q","cmd":"list","auth":auth,**fields}
            return self.raw(json.dumps(req).encode()+b"\n",code)
        self.assertEqual(submit(0),{"v":1,"id":"q","ok":[]})
        self.assertEqual(submit(2,v=22)["error"],"incompatible")
        self.assertEqual(submit(2,cmd="missing")["error"],"unknown_command")
        for fields in ({"args":{"unknown":True}},{"id":""},{"timeout_ms":0},
                       {"timeout_ms":5001},{"auth":"A"*64},{"unrecognized":True}):
            self.assertEqual(submit(2,**fields)["error"],"invalid_request")
        self.assertEqual(submit(3,cmd="operation",ticket="0"*32)["error"],"expired")
        self.assertEqual(self.raw(b'{"v":1}\n',2)["error"],"invalid_request")
        self.assertEqual(self.raw(b"\xff\n",2)["error"],"invalid_request")
        self.assertEqual(self.raw(b"x"*(64*1024)+b"\n",2)["error"],"oversize")
        self.assertEqual(self.raw(b"{",4)["error"],"disconnected")
        self.assertEqual(self.client.manage("list"),[])

    def test_blocked_output_has_one_deadline_even_on_the_error_path(self):
        # Fill an anonymous pipe and keep its reader open. Neither a failed
        # response nor a parse failure can write an unbounded diagnostic.
        invalid = dict(v=1, id="x", cmd="missing", auth="a" * 64)
        for raw, code in ((b"!\n", 2), (json.dumps(invalid).encode() + b"\n", 4)):
            read, write = os.pipe()
            with os.fdopen(read, "rb", buffering=0) as reader:
                with os.fdopen(write, "wb", buffering=0):
                    os.set_blocking(write, False)
                    size = 0
                    try:
                        while True:
                            size += os.write(write, b"x" * 512)
                    except BlockingIOError:
                        pass
                    os.set_blocking(write, True)
                    self.assertGreater(size, 0)
                    result = subprocess.run([CLI, "request"], input=raw, stdout=write,
                                            stderr=subprocess.PIPE, timeout=3.8)
                    self.assertEqual((result.returncode, result.stderr), (code, b""))
                self.assertEqual(reader.read(), b"x" * size)

    def test_incomplete_frame_and_independent_stop(self):
        run=self.launch().ready()
        with self.client.process("control") as proc:
            start=time.monotonic()
            proc.stdin.write(b"{")
            proc.stdin.flush()
            time.sleep(.2)
            self.assertEqual(run.manage("status")["health"],"interactive")
            self.assertTrue(run.manage("stop")["accepted"])
            proc.wait(timeout=6)
            self.assertEqual(proc.returncode,4)
            self.assertEqual(json.loads(proc.stdout.read())["error"],"deadline")
            self.assertLess(time.monotonic()-start,6.5)

    def test_control_binding_and_obsolete_input(self):
        run=self.launch().ready()
        req=dict(v=2,id="q",cmd="tree",auth=self.client.auth,**run.target)
        raw=lambda fields: json.dumps({**req,**fields}).encode()+b"\n"
        self.assertEqual(self.raw(raw({}),0,"control")["error"],"hello_required")
        self.assertEqual(self.raw(raw({"v":3,"cmd":"hello"}),0,"control")["error"],"incompatible")
        with self.assertRaisesRegex(EngineError,"invalid_request"):
            run.call("touch",{"x":2,"y":3,"revision":1,"unused":1},self.client.reserve())
        with self.assertRaisesRegex(EngineError,"invalid_request"):
            run.call("touch",{"x":2,"y":3,"revision":1})
        with self.assertRaisesRegex(EngineError,"outside_surface"):
            run.call("touch",{"x":-1,"y":3,"revision":1},self.client.reserve())
        self.assertEqual(node(run.call("tree"),"count")["label"],"0")

    def test_forged_endpoint_receives_no_credential(self):
        run=self.launch().ready()
        path=run.target["generation"]+".live.sock"
        prev=os.getcwd()
        os.chdir(self.root)
        try:
            os.rename(path,"legitimate")
            try:
                with socket.socket(socket.AF_UNIX) as forged:
                    forged.bind(path)
                    forged.listen(1)
                    forged.settimeout(4)
                    with self.assertRaisesRegex(EngineError,"denied"):
                        run.call("tree")
                    with forged.accept()[0] as connection:
                        self.assertEqual(connection.recv(1),b"")
            finally:
                os.replace("legitimate",path)
        finally:
            os.chdir(prev)
        run.disconnect()
        self.assertEqual(node(run.call("tree"),"count")["label"],"0")

    def test_build_replacement_and_unsafe_source(self):
        args=self.inspect()
        with self.assertRaisesRegex(EngineError,"invalid_build"):
            self.client.manage("inspect",args={"path":str(self.root/"missing")})
        path=self.root.parent / (self.root.name+"-input.app")
        try:
            shutil.copytree(args["path"],path)
            args["path"]=str(path)
            extra=path/"extra"
            extra.write_text("unexpected")
            with self.assertRaisesRegex(EngineError,"build_changed"):
                self.client.manage("launch",args=args,ticket=self.client.reserve())
            extra.unlink()
            extra.symlink_to(self.root)
            with self.assertRaisesRegex(EngineError,"unsafe_storage"):
                self.client.manage("inspect",args={"path":str(path)})
            extra.unlink()
            binary = path/"Counter"
            contents = bytearray(binary.read_bytes())
            self.assertEqual(contents[:4],b"\xcf\xfa\xed\xfe")
            contents[12:16] = (6).to_bytes(4,"little")  # A dylib cannot be the main program.
            binary.write_bytes(contents)
            with self.assertRaisesRegex(EngineError,"invalid_build"):
                self.client.manage("inspect",args={"path":str(path)})
            binary.write_bytes(b"\xcf\xfa\xed\xfe")
            with self.assertRaisesRegex(EngineError,"invalid_build"):
                self.client.manage("inspect",args={"path":str(path)})
            self.assertEqual(self.client.manage("list"),[])
        finally:
            shutil.rmtree(path,ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
