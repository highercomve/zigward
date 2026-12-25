"""Runs bench/bench.zig in a fresh process per result, in random order.

zig build bench
python3 bench/run.py <allocators> <workload[:threads],...> <repetitions> [parallel]
python3 bench/run.py smp,c,mimalloc,ward pair32,churn,json,churn:4 5
"""
import subprocess,sys,threading,queue,random,collections
allocs=sys.argv[1].split(','); works=sys.argv[2].split(','); reps=int(sys.argv[3]); par=int(sys.argv[4]) if len(sys.argv)>4 else 1
jobs=[(a,w) for _ in range(reps) for a in allocs for w in works]; random.seed(1); random.shuffle(jobs)
q=queue.Queue(); [q.put(j) for j in jobs]; res=collections.defaultdict(list)
def worker(core):
    while True:
        try: a,w=q.get_nowait()
        except queue.Empty: return
        name,_,t=w.partition(':'); t=t or '1'
        cmd=['zig-out/bin/bench',a,name,t]
        if t=='1' and name!='remote': cmd=['taskset','-c',str(core)]+cmd
        p=subprocess.run(cmd,capture_output=True,text=True)
        if p.returncode or not p.stdout: res[(w,a)].append((float('nan'),0,0)); print('FAIL',a,w,p.returncode,p.stderr[:300]); continue
        f=p.stdout.split(); res[(w,a)].append((float(f[3]),int(f[4]),int(f[5])))
ts=[threading.Thread(target=worker,args=(c,)) for c in range(1,1+par)]
[t.start() for t in ts]; [t.join() for t in ts]
print('ns per operation of each thread (min of reps) [final RSS MB]'); print('%-10s'%''+''.join('%19s'%a for a in allocs))
for w in works:
    print('%-10s'%w+''.join('%11.1f [%5.1f]'%(min(r[0] for r in res[(w,a)]),min(r[2] for r in res[(w,a)])/1024) for a in allocs))
