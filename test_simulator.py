import asyncio, sys, secrets
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
import tracker_desktop as td, tag_simulator as ts
core = ts.TagCore(path=None)
rang=[]; core.on_find=lambda: rang.append(1)
class L:
    async def read(s,u): return core.read(u)
    async def write(s,u,d):
        try: core.write(u,d)
        except ts.Denied: pass
async def go():
    t = td.parse_code("TRK1:"+core.seed.hex(),"a")
    m,_=core.adv_payloads(); assert t.match_track(m[2:18]) is not None
    ok=secrets.token_bytes(16)
    await td.run_commands(t,L(),[(td.CLAIM,b"",ok)],claim=True)
    t.role,t.slot,t.admin="owner",0,ok.hex()
    await td.run_commands(t,L(),[(td.REKEY,b"",secrets.token_bytes(16))])
    assert t.role=="owner" and t.track==core.track.hex()
    m,s=core.adv_payloads(); assert t.match_track(m[2:18]) is not None, "after time"
    assert t.match_admin(s) is not None
    await td.run_commands(t,L(),[(td.FIND,b"",None)]); assert rang
    # second claim denied
    t2 = td.parse_code("TRK1:"+core.seed.hex(),"b")
    await td.run_commands(t2,L(),[(td.CLAIM,b"",secrets.token_bytes(16))],claim=True)
    assert core.slots[0]["key"]==ok.hex()
    # operator add + leave owner -> operator promoted
    opk=secrets.token_bytes(16)
    await td.run_commands(t,L(),[(td.ADD_OPERATOR,bytes([1]),opk)])
    op=td.parse_code("TRKO:1:"+opk.hex(),"o")
    await td.run_commands(op,L(),[]); assert op.role=="operator" and op.track==t.track
    await td.run_commands(t,L(),[(td.LEAVE,b"",None)],sync=False)
    await td.run_commands(op,L(),[]); assert op.role=="owner"
    await td.run_commands(op,L(),[(td.LEAVE,b"",None)],sync=False)
    assert not core.claimed() and core.track==core.seed
    # stealth call
    core.cfg["mode"]=1; core.time_offset=0
    import time; k=ts.derive(core.track,3); mi=int(time.time())//60
    tok=ts.aes(k,mi.to_bytes(4,"big")+bytes(12))[:8]
    assert not core.advertising(); assert core.check_call(bytes([0xA8])+tok+bytes(8)); assert core.advertising()
    print("สติ๊กเกอร์จำลองผ่านทุกกรณี ✓"); 
asyncio.run(go())
