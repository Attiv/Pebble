"""TLS-only, disposable IMAP flag fixture. No real accounts, mail or external sockets."""
import asyncio, json, re, ssl, sys
BOXES={"INBOX":{i:False for i in range(1,53)}, "Archive":{1:False}}

def uids(seq, available):
    ids=set()
    for part in seq.split(','):
        parts=part.split(':')
        lo=int(parts[0]); hi=int(parts[-1]); assert 0<lo<=hi<=1000
        ids.update(range(lo,hi+1))
    assert ids and ids<=available.keys()
    return sorted(ids)

async def serve(r,w):
    def say(s):w.write((s+'\r\n').encode())
    authed=False;box=None;say('* OK [CAPABILITY IMAP4rev1] fixture')
    try:
        while raw:=await asyncio.wait_for(r.readline(),45):
            t,_,rest=raw.decode().rstrip().partition(' '); verb,_,args=rest.partition(' ');verb=verb.upper()
            if verb=='CAPABILITY':say('* CAPABILITY IMAP4rev1')
            elif verb=='LOGIN':
                if not re.fullmatch(r'"?fixture"? "?synthetic-mail-only"?',args):say(t+' NO');continue
                authed=True; print('TLS login',flush=True)
            elif not authed:say(t+' NO authentication required');continue
            elif verb=='LIST':
                for name in BOXES:say('* LIST (\\HasNoChildren) "/" "'+name+'"')
            elif verb in ('SELECT','EXAMINE'):
                b=args.strip('"')
                if b not in BOXES:say(t+' NO no such folder');continue
                box=b;say(f'* {len(BOXES[b])} EXISTS');say('* 0 RECENT');say('* OK [UIDVALIDITY 1] stable');say(f'* OK [UIDNEXT {len(BOXES[b])+1}] next')
                say(t+' OK [READ-WRITE] SELECT');continue
            elif verb=='UID' and box is not None:
                cmd,_,a=args.partition(' ');seq,_,flags=a.partition(' ')
                if cmd=='STORE' and '+FLAGS' in flags.upper() and '\\SEEN' in flags.upper():
                    chosen=uids(seq,BOXES[box])
                    for uid in chosen:BOXES[box][uid]=True
                    print('STORE acknowledged',box,len(chosen),flush=True)
                elif cmd=='FETCH' and 'FLAGS' in flags.upper():
                    chosen=uids(seq,BOXES[box])
                    for uid in chosen:
                        flags='\\Seen' if BOXES[box][uid] else ''
                        say(f'* {uid} FETCH (UID {uid} FLAGS ({flags}))')
                    print('FETCH readback',box,sum(BOXES[box][uid] for uid in chosen),'of',len(chosen),flush=True)
                elif cmd=='SEARCH':say('* SEARCH '+' '.join(map(str,BOXES[box])))
                else:say(t+' BAD unsupported');continue
            elif verb=='LOGOUT':say('* BYE');say(t+' OK logged out');break
            elif verb not in ('NOOP','CLOSE'):say(t+' BAD unsupported');continue
            say(t+' OK completed');await w.drain()
        await w.drain()
    except (TimeoutError,ValueError,AssertionError,ConnectionError):pass
    finally:w.close()
async def main():
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);ctx.minimum_version=ssl.TLSVersion.TLSv1_2;ctx.load_cert_chain(sys.argv[1],sys.argv[2])
    server=await asyncio.start_server(serve,'127.0.0.1',0,ssl=ctx)
    print(server.sockets[0].getsockname()[1],flush=True)
    async with server:await server.serve_forever()
if __name__=='__main__':asyncio.run(main())
