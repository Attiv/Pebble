"""Disposable, TLS-only, loopback IMAP/POP3/SMTP fixture; never relays mail.

Run: python3 tool/loopback_mail_fixture.py /path/to/test-cert /path/to/test-key
The first line lists the three temporary ports. No credentials or mail are logged.
"""
import asyncio
import base64
import json
import shlex
import ssl
import sys

USERS = {p + '@example.invalid' for p in ('imap', 'imap2', 'imap3', 'pop3')}
PASSWORD = 'synthetic-mail-only'
boxes = {
    u: [(f'From: Local <source@example.invalid>\r\nTo: {u}\r\n'
         f'Subject: Initial {u.split("@")[0]}\r\nMessage-ID: <seed-{u}>\r\n'
         'Date: Tue, 8 Dec 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n'
         'Content-Type: text/plain; charset=utf-8\r\n\r\nSynthetic initial body.\r\n').encode()]
    for u in USERS
}

async def serve(reader, writer, proto, ctx):
    def send(line):
        writer.write((line + '\r\n').encode())
    def evidence(event):
        print(proto, event, flush=True)
    auth, folder, sender, recipient = '', 'INBOX', '', ''
    pending_user = ''
    try:
        encrypted = writer.get_extra_info('ssl_object') is not None
        if encrypted: evidence(writer.get_extra_info('ssl_object').version())
        send({'imap':'* OK [CAPABILITY IMAP4rev1] loopback fixture', 'pop3':'+OK loopback', 'smtp':'220 localhost fixture'}[proto])
        while data := await asyncio.wait_for(reader.readline(), 65):
            words = shlex.split(data.decode().strip(), posix=True)
            if not words: break
            if not encrypted:
                if proto == 'smtp' and words[0].upper()=='EHLO':
                    send('250-localhost'); send('250 STARTTLS')
                elif proto == 'imap' and len(words)==2 and words[1].upper()=='CAPABILITY':
                    send('* CAPABILITY IMAP4rev1 STARTTLS LOGINDISABLED'); send(words[0]+' OK CAPABILITY')
                elif ((proto=='smtp' and words==['STARTTLS']) or
                      (proto=='pop3' and words==['STLS']) or
                      (proto=='imap' and len(words)==2 and words[1].upper()=='STARTTLS')):
                    send({'smtp':'220 begin TLS','pop3':'+OK begin TLS','imap':words[0]+' OK begin TLS'}[proto])
                    await writer.drain()
                    await writer.start_tls(ctx,ssl_handshake_timeout=12)
                    encrypted=True; evidence('upgrade '+writer.get_extra_info('ssl_object').version())
                else:
                    evidence('clear command refused'); break
                await writer.drain()
                continue
            if proto == 'imap':
                tag, verb, *args = words
                verb = verb.upper()
                if verb == 'LOGIN':
                    if len(args) != 2 or args[0] not in USERS or args[1] != PASSWORD:
                        send(tag + ' NO authentication failed'); continue
                    auth = args[0]; evidence('authenticated')
                elif verb == 'CAPABILITY': send('* CAPABILITY IMAP4rev1')
                elif verb == 'LOGOUT':
                    send('* BYE'); send(tag + ' OK logout'); break
                elif not auth: send(tag+' NO authenticate first'); continue
                elif verb == 'LIST':
                    if args[-1] == '': send('* LIST (\\Noselect) "/" ""')
                    else:
                        send('* LIST (\\HasNoChildren) "/" "INBOX"')
                        send('* LIST (\\HasNoChildren \\Sent) "/" "Sent"')
                elif verb in ('SELECT','EXAMINE'):
                    folder=args[0]
                    n=len(boxes[auth]) if folder=='INBOX' else 0
                    send('* FLAGS (\\Seen)'); send(f'* {n} EXISTS')
                    send('* 0 RECENT'); send('* OK [UIDVALIDITY 1] fixture')
                    send(f'* OK [UIDNEXT {n+1}] fixture')
                elif verb in ('FETCH','UID','SEARCH'):
                    if folder=='INBOX': messages=boxes[auth]
                    else: messages=[]
                    if verb=='UID': verb, *args=args
                    if verb.upper()=='FETCH':
                        span = args[0].split(':')
                        wanted=(int(span[0]), int(span[-1]) if span[-1]!='*' else len(messages))
                        for i, msg in enumerate(messages,1):
                            if wanted[0] <= i <= wanted[1]:
                                if 'BODY' in ' '.join(args).upper():
                                    send(f'* {i} FETCH (UID {i} BODY[] {{{len(msg)}}}'); writer.write(msg); send(')'); evidence('body delivered')
                                else: send(f'* {i} FETCH (UID {i} FLAGS ())')
                    elif verb.upper()=='SEARCH': send('* SEARCH ' + ' '.join(map(str,range(1,len(messages)+1))))
                    else: send(tag+' BAD unsupported'); continue
                elif verb!='NOOP': evidence('unsupported '+verb); send(tag+' BAD unsupported'); continue
                send(tag+' OK '+verb+' completed')
            elif proto=='pop3':
                verb,*args=words; verb=verb.upper()
                if verb=='USER' and args == ['pop3@example.invalid']: pending_user=args[0]; send('+OK')
                elif verb=='PASS' and args==[PASSWORD] and pending_user:
                    auth=pending_user; evidence('authenticated'); send('+OK')
                elif verb=='QUIT': send('+OK'); break
                elif not auth: send('-ERR authenticate first')
                elif verb in ('UIDL','LIST'):
                    send('+OK')
                    for i,msg in enumerate(boxes[auth],1): send(f'{i} ' + (f'uid-{i}' if verb=='UIDL' else str(len(msg))))
                    send('.')
                elif verb=='RETR' and len(args)==1 and 1<=int(args[0])<=len(boxes[auth]):
                    send('+OK'); msg=boxes[auth][int(args[0])-1]
                    writer.write(b'\r\n'.join(b'.'+s if s.startswith(b'.') else s for s in msg.split(b'\r\n'))); send('.'); evidence('body delivered')
                else: send('-ERR unsupported')
            else:
                verb=words[0].upper()
                if verb=='EHLO': send('250-localhost'); send('250 AUTH PLAIN')
                elif verb=='AUTH' and len(words)==3 and words[1]=='PLAIN':
                    args=base64.b64decode(words[2],validate=True).decode().split('\x00')
                    if len(args)==3 and args[1] in USERS and args[2]==PASSWORD:
                        auth=args[1]; evidence('authenticated'); send('235 OK')
                    else: send('535 authentication failed')
                elif verb=='QUIT': send('221 goodbye'); break
                elif not auth: send('530 authenticate first')
                elif verb=='NOOP': send('250 ok')
                elif verb=='MAIL' and words[1:]==[f'FROM:<{auth}>']: sender=auth; recipient=''; send('250 ok')
                elif verb=='RCPT' and sender and words[1:]==[f'TO:<{auth}>']: recipient=auth; send('250 ok')
                elif verb=='DATA' and sender and recipient:
                    send('354 continue'); await writer.drain(); content=bytearray()
                    while line:=await asyncio.wait_for(reader.readline(),20):
                        if line==b'.\r\n': break
                        content+=line[1:] if line.startswith(b'..') else line
                        if len(content)>256*1024: raise ValueError('oversize')
                    else: break
                    boxes[recipient].append(bytes(content)); sender=recipient=''; send('250 local delivery accepted'); evidence('one accepted')
                else: send('550 local synthetic self-delivery only')
            await writer.drain()
        await writer.drain()
    except (asyncio.TimeoutError, ConnectionError, ValueError, ssl.SSLError):
        evidence('session ended')
    finally:
        writer.close()

async def main():
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(sys.argv[1], sys.argv[2])
    servers={}
    for p in ('imap','pop3','smtp'):
        for upgrade in (False,True):
            name = p+('_upgrade' if upgrade else '')
            servers[name]=await asyncio.start_server(lambda r,w,p=p: serve(r,w,p,ctx),'127.0.0.1',0,ssl=None if upgrade else ctx)
    print(json.dumps({p:s.sockets[0].getsockname()[1] for p,s in servers.items()}),flush=True)
    await asyncio.gather(*(s.serve_forever() for s in servers.values()))

if __name__ == '__main__': asyncio.run(main())
