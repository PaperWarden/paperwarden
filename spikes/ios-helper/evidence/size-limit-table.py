import json,sys,collections
R=[json.loads(l) for l in open(sys.argv[1])]
print(R[-1]['step'],R[-1].get('why',''),'app pids',len({r['appPid'] for r in R}),'rows',sum(r['step']=='limit' for r in R))
T=collections.OrderedDict(); runs=0; odd=set()
for r in R:
    if r['step']!='limit': continue
    g,b=r['largestThatWorked'],r['smallestThatFailed']; runs+=g.get('runs',0)+b.get('runs',0)
    odd|=set(b.get('answers',[]))|set(g.get('answers',[]))
    ok=('%s'%g['inputMB']+('' if g['worked']==g['runs'] else '(%s/%s)'%(g['worked'],g['runs']))) if g else '-'
    T.setdefault(r['tool'],{})[(r['kind'],r['way'])]='%s <%s'%(ok,b.get('inputMB','?'))+('' if b.get('worked',0)==0 else '(%s/%s)'%(b['worked'],b['runs']))
cols=[(k,w) for w in('as the service','in place') for k in('scans','picture','text')]
print('%-22s'%'works <fails',*['%-17s'%((k+' '+w[:6])) for k,w in cols])
for t,v in T.items(): print('%-22s'%t,*['%-17s'%v.get(c,'') for c in cols])
print('answers',odd,'(runs at the edges',runs,')')
print([(r['tool'],r['kind'],r['smallestThatFailed'].get('peakMB'),r['smallestThatFailed'].get('answers')) for r in R if r['step']=='limit' and r['smallestThatFailed'].get('peakMB',35)<34])
print([(r['tool'],r['kind'],r['largestThatWorked'].get('pages'),r['largestThatWorked'].get('outputMB')) for r in R if r['step']=='limit' and r['tool'].startswith('redact')])
