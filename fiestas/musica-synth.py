# Arreglo propio de "Jingle Bells" (James Lord Pierpont, 1857, dominio público) sintetizado
import numpy as np, wave, sys
SR=44100; TOTAL=float(sys.argv[1]) if len(sys.argv)>1 else 47.0
LARGO=TOTAL>=42  # corto (Pay Retailers): intro + estribillo
BEATS=4+64+(32 if LARGO else 0)+4; BPM=BEATS/(TOTAL-1.0)*60; B=60/BPM
N=int(SR*TOTAL)+SR; L=np.zeros(N); Rr=np.zeros(N)
def hz(n): return 440*2**((n-69)/12)
NT={'C':60,'D':62,'E':64,'F':65,'G':67,'A':69,'B':71}
def m(s,o=1): return NT[s[0]]+(1 if '#' in s else 0)+12*o
def add(sig,t,pan=0.0,g=1.0):
    i=int(t*SR); j=min(N,i+len(sig)); sig=sig[:j-i]*g
    L[i:j]+=sig*(1-pan)/1.0; Rr[i:j]+=sig*(1+pan)/1.0
def bell(f,d,amp):
    t=np.arange(int(SR*max(d,1.2)))/SR
    s=sum(a*np.sin(2*np.pi*f*r*t)*np.exp(-t*k) for r,a,k in [(1,1,3.2),(2,.45,5),(3.01,.22,8),(4.2,.12,11),(5.4,.06,15)])
    return amp*s*np.minimum(1,t/0.004)
def bass(f,d,amp):
    t=np.arange(int(SR*d))/SR
    s=np.sin(2*np.pi*f*t)+.35*np.sin(4*np.pi*f*t)+.12*np.sin(6*np.pi*f*t)
    return amp*s*np.exp(-t*2.2)*np.minimum(1,t/0.01)*np.minimum(1,(d-t)/0.03)
def pad(fs,d,amp):
    t=np.arange(int(SR*d))/SR; s=0
    for f in fs:
        for det in (-.25,.25): s=s+np.sin(2*np.pi*(f+det)*t)+.25*np.sin(4*np.pi*(f+det)*t)
    env=np.minimum(1,t/0.25)*np.minimum(1,(d-t)/0.3)
    return amp*s/len(fs)*env
rng=np.random.default_rng(7)
def sleigh(amp):
    t=np.arange(int(SR*0.12))/SR; n=rng.standard_normal(len(t))
    n=np.diff(np.concatenate([[0],n]))  # agudo
    tone=sum(np.sin(2*np.pi*f*t+rng.random()*6) for f in (5200,6900,8300,9800))
    return amp*(0.6*n+0.4*tone)*np.exp(-t*38)
# melodía del estribillo (nota, duración en negras)
A1=[('E',1),('E',1),('E',2),('E',1),('E',1),('E',2),('E',1),('G',1),('C',1.5),('D',.5),('E',4),
    ('F',1),('F',1),('F',1.5),('F',.5),('F',1),('E',1),('E',1),('E',.5),('E',.5)]
FIN1=[('E',1),('D',1),('D',1),('E',1),('D',2),('G',2)]
FIN2=[('F',1),('F',1),('F',1),('F',1),('F',1),('E',1),('E',1),('E',.5),('E',.5),('G',1),('G',1),('F',1),('D',1),('C',4)]
MEL=A1+FIN1+A1[:11]+FIN2
CH=['C','C','C','C','F','C','D7','G7','C','C','C','C','F','C','G7','C']
CD={'C':[48,52,55],'F':[53,57,60],'D7':[50,54,57,60],'G7':[43,47,50,53]}
RAIZ={'C':36,'F':41,'D7':38,'G7':43}
def frase(t0,vuelta,mel=None,ch=None):
    mel=mel or MEL; ch=ch or CH
    t=t0
    for n,d in mel:
        f=hz(NT[n]+12)
        add(bell(f,d*B,.30),t,pan=-.15)
        if vuelta: add(bell(f*2,d*B,.07),t+0.002,pan=.4)  # glockenspiel arriba en la 2da vuelta
        t+=d*B
    for b,c in enumerate(ch):
        tb=t0+b*4*B
        add(pad([hz(x+12) for x in CD[c]],4*B,.05),tb)
        r=RAIZ[c]
        for k,(st,iv) in enumerate([(0,0),(1,7),(2,0),(3,7)]):
            add(bass(hz(r+iv),B*.9,.22),tb+st*B)
    return t
# cascabeles en corcheas con acento
for k in range(int(BEATS*2)):
    tt=k*B/2; add(sleigh(.10 if k%2==0 else .055),tt,pan=.35 if k%2 else -.35)
# intro: 1 compás de cascabeles y bajo
for st in range(4): add(bass(hz(36+(7 if st%2 else 0)),B*.9,.2),st*B)
t=frase(4*B,False)
if LARGO: t=frase(t,True,A1[:11]+FIN2,CH[8:])
# acorde final con campanas
for i,x in enumerate([72,76,79,84]): add(bell(hz(x),3,.18),t+i*0.06,pan=(i-1.5)*.2)
add(bass(hz(36),3*B,.3),t); add(pad([hz(x+12) for x in CD['C']],1.6,.06),t)
end=int(TOTAL*SR); L=L[:end]; Rr=Rr[:end]
fo=int(1.2*SR); w=np.linspace(1,0,fo)**2; L[-fo:]*=w; Rr[-fo:]*=w
x=np.stack([L,Rr],1); x=np.tanh(x/np.max(np.abs(x))*1.3)/np.tanh(1.3)*0.85
wv=wave.open(sys.argv[2] if len(sys.argv)>2 else 'musica.wav','wb'); wv.setnchannels(2); wv.setsampwidth(2); wv.setframerate(SR)
wv.writeframes((x*32767).astype('<i2').tobytes()); wv.close(); print('BPM',round(BPM),'dur',TOTAL)
