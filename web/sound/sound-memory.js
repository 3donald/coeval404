// SOUND MEMORY / 011, standalone Web Audio engine, adapted from approved studio.
// COEVAL World: plays through the world's own AudioContext (ctx) into its gain node (out), so the visitor's first tap unlocks it and the world mute applies.
export const defaultSettings = {
  "params": {
    "drone": 5,
    "strings": 0,
    "guitar": 0,
    "choir": 0,
    "voice": 75,
    "grain": 0,
    "sub": 68,
    "bass": 48,
    "wall": 26,
    "beat": 10,
    "impact": 24,
    "metal": 0,
    "ritual": 12,
    "radio": 0,
    "sequence": 26,
    "dissonance": 0,
    "reverb": 52,
    "instability": 4,
    "master": 42,
    "speed": 80,
    "fragment": 45,
    "grainSize": 24,
    "density": 37,
    "tempo": 64,
    "evolution": 45,
    "variation": 72,
    "ritualRate": 20,
    "surgeRate": 35,
    "surgePower": 65,
    "surgeBells": 65
  },
  "key": "45",
  "auto": true,
  "silence": true,
  "reverse": true,
  "loop": false
};
export function createSoundMemory({settings=defaultSettings, audioUrls=[new URL('./voice-01.m4a',import.meta.url)], onEvent=()=>{}, ctx:sharedCtx=null, out:sharedOut=null}={}) {
 const params={...defaultSettings.params,...settings.params};
 const state={...defaultSettings,...settings};
 const nodes={};
 for(const k of ['auto','silence','reverse','loop']) nodes[k]={checked:state[k]};
 nodes.key={value:state.key};
 const $=id=>nodes[id]??(nodes[id]={});
let motif=[0,7,10,3],motifIndex=0,harmonicShift=0,sceneSpace=1;let ctx,master,compressor,wet,send,filter,analyser,recordDest,recorder,timer,running=false,archive=[],buses={},voices=[],active=new Set(),noiseBuffer,scene=0,nextScene=0,nextPulse=0,nextVoice=0,nextGrain=0,nextTape=0,nextRitual=0,nextRadio=0,nextSequence=0,seqIndex=0,sceneBias=Array(16).fill(1);const rand=(a,b)=>a+Math.random()*(b-a),pick=a=>a[Math.floor(Math.random()*a.length)],hz=m=>440*2**((m-69)/12),root=()=>+$('key').value;function smooth(p,v,t=.2){p.setTargetAtTime(v,ctx.currentTime,t)}function track(n){active.add(n);n.onended=()=>{active.delete(n);try{n.disconnect()}catch{}};return n}function noise(seconds){let b=ctx.createBuffer(1,ctx.sampleRate*seconds,ctx.sampleRate),d=b.getChannelData(0);for(let i=0;i<d.length;i++)d[i]=Math.random()*2-1;return b}function impulse(){let b=ctx.createBuffer(2,ctx.sampleRate*5,ctx.sampleRate);for(let c=0;c<2;c++){let d=b.getChannelData(c);for(let i=0;i<d.length;i++)d[i]=(Math.random()*2-1)*Math.pow(1-i/d.length,3)}return b}function setup(){ctx=sharedCtx||new (window.AudioContext||window.webkitAudioContext)();master=ctx.createGain();master.gain.value=0;compressor=ctx.createDynamicsCompressor();compressor.threshold.value=-18;compressor.ratio.value=8;analyser=ctx.createAnalyser();analyser.fftSize=2048;master.connect(compressor);compressor.connect(analyser);analyser.connect(sharedOut||ctx.destination);filter=ctx.createBiquadFilter();filter.type='lowpass';filter.frequency.value=7000;filter.connect(master);send=ctx.createGain();let conv=ctx.createConvolver();conv.buffer=impulse();wet=ctx.createGain();send.connect(conv).connect(wet).connect(master);for(const k of ['drone','strings','guitar','choir','voice','noise','grain','sub','bass','wall','beat','impact','metal','ritual','radio','sequence','surgeBell','surgeVoice']){let g=ctx.createGain();g.gain.value=0;g.connect(filter);if(k!=='noise'&&k!=='sub'&&k!=='bass'&&k!=='impact'&&k!=='beat')g.connect(send);buses[k]=g}noiseBuffer=noise(4);buses.surgeBell.gain.value=1;buses.surgeVoice.gain.value=1}
function sustained(layer,offsets,type,cutoff,amp){for(const [i,off] of offsets.entries()){let o=ctx.createOscillator(),g=ctx.createGain(),f=ctx.createBiquadFilter(),pan=ctx.createStereoPanner();o.type=type;o.frequency.value=hz(root()+off);o.detune.value=rand(-9,9);f.type='lowpass';f.frequency.value=cutoff;f.Q.value=0.7;g.gain.value=amp/offsets.length;pan.pan.value=layer==='sub'?0:layer==='bass'?rand(-.12,.12):rand(-.65,.65);o.connect(f).connect(g).connect(pan).connect(buses[layer]);track(o);o.start();voices.push({o,g,f,off,amp:amp/offsets.length,cutoff,phase:rand(0,6.28),layer,i})}}
function startLayers(){voices=[];sustained('sub',[-12],'sine',180,.42);sustained('bass',[-12,0],'sawtooth',260,.24);sustained('wall',[0,7,12,15],'triangle',650,.19);choirLayer();sustained('drone',[-12,0,7,12],'sine',450,.34);sustained('strings',[12,15,19],'triangle',850,.16);sustained('guitar',[0,7,12],'triangle',650,.14)}
function choirLayer(){for(const [i,off] of [12,15,19,22].entries()){let o=track(ctx.createOscillator()),g=ctx.createGain(),p=ctx.createStereoPanner(),mix=ctx.createGain();o.type='sawtooth';o.frequency.value=hz(root()+off);p.pan.value=rand(-.8,.8);for(const [freq,weight] of [[420,.7],[850,.22],[1550,.06]]){let f=ctx.createBiquadFilter(),a=ctx.createGain();f.type='bandpass';f.frequency.value=freq;f.Q.value=1.5;a.gain.value=weight;o.connect(f).connect(a).connect(mix)}let f=ctx.createBiquadFilter();f.type='lowpass';f.frequency.value=1400;mix.connect(f).connect(g).connect(p).connect(buses.choir);g.gain.value=.12;voices.push({o,g,f,off,amp:.12,cutoff:1400,phase:rand(0,6.28),layer:'choir',i});o.start()}}
function impact(){if(!running)return;let t=ctx.currentTime+.015,o=track(ctx.createOscillator()),g=ctx.createGain(),sh=ctx.createWaveShaper();let curve=new Float32Array(1024);for(let i=0;i<curve.length;i++)curve[i]=Math.tanh(3*(i/511.5-1));sh.curve=curve;sh.oversample='2x';let f=ctx.createBiquadFilter();f.type='lowpass';f.frequency.value=650;let base=hz(root()+harmonicShift-12);if(base<35)base*=2;o.frequency.setValueAtTime(base*1.35,t);o.frequency.exponentialRampToValueAtTime(base,t+.12);g.gain.setValueAtTime(.0001,t);g.gain.exponentialRampToValueAtTime(.35,t+.015);g.gain.exponentialRampToValueAtTime(.0001,t+1.6);o.connect(sh).connect(f).connect(g).connect(buses.impact);o.start(t);o.stop(t+1.65)}
function percussion(hat=false){let t=ctx.currentTime+.02,n=track(ctx.createBufferSource()),f=ctx.createBiquadFilter(),g=ctx.createGain();n.buffer=noiseBuffer;f.type='bandpass';f.frequency.value=hat?6500:1250;f.Q.value=hat?.8:1.2;let dur=hat?.09:.32;g.gain.setValueAtTime(.0001,t);g.gain.exponentialRampToValueAtTime(hat?.065:.18,t+.005);g.gain.exponentialRampToValueAtTime(.0001,t+dur);n.connect(f).connect(g).connect(buses.beat);n.start(t,rand(0,2));n.stop(t+dur+.02)}
function pulse(){let step=pulseStep++%rhythmPattern.length;if(rhythmPattern[step]&&Math.random()<.85)impact();if(step%3===2&&Math.random()<.4)percussion();if(Math.random()<.20)percussion(true)}
// Original electroacoustic textures: inharmonic FM, struck metal and unstable radio.
function spectralEvent(layer,base,duration,partials,level){
 if(!running||params[layer]===0)return;
 const t=ctx.currentTime+.025,env=ctx.createGain(),pan=ctx.createStereoPanner();
 pan.pan.value=rand(-.8,.8);env.connect(pan).connect(buses[layer]);
 env.gain.setValueAtTime(.0001,t);env.gain.exponentialRampToValueAtTime(level,t+Math.min(.18,duration*.15));env.gain.exponentialRampToValueAtTime(.0001,t+duration);
 let remaining=partials.length;
 for(const [ratio,weight] of partials){const o=track(ctx.createOscillator()),g=ctx.createGain();o.type='sine';o.frequency.setValueAtTime(base*ratio,t);o.frequency.exponentialRampToValueAtTime(base*ratio,t+duration);g.gain.value=weight;o.connect(g).connect(env);const clean=o.onended;o.onended=()=>{clean();g.disconnect();if(--remaining===0){env.disconnect();pan.disconnect()}};o.start(t);o.stop(t+duration+.01)}
}
function radioEvent(){if(!params.radio)return;const t=ctx.currentTime+.02,d=rand(1.5,5),n=track(ctx.createBufferSource()),f=ctx.createBiquadFilter(),g=ctx.createGain(),p=ctx.createStereoPanner();n.buffer=noiseBuffer;n.loop=true;f.type='bandpass';f.Q.value=1.2;f.frequency.setValueAtTime(rand(250,700),t);p.pan.value=rand(-.8,.8);g.gain.setValueAtTime(.0001,t);g.gain.exponentialRampToValueAtTime(.15,t+d*.25);g.gain.exponentialRampToValueAtTime(.0001,t+d);n.connect(f).connect(g).connect(p).connect(buses.radio);const clean=n.onended;n.onended=()=>{clean();f.disconnect();g.disconnect();p.disconnect()};n.start(t);n.stop(t+d+.02)}
function ritualEvent(){let base=hz(root()+harmonicShift+pick([12,19,24,31]));spectralEvent('ritual',base,rand(3,9),[[1,.5],[2.01,.22],[2.76,.14],[4.12,.08],[5.43,.04]],.16);if(Math.random()<.7)spectralEvent('metal',base*rand(.35,.8),rand(4,12),[[1,.4],[1.414,.22],[2.37,.2],[3.17,.12],[5.1,.06]],.12)}
function sequenceEvent(){
 if(!params.sequence)return;
 const off=pattern[seqIndex++%pattern.length];if(off===null)return;
 const t=ctx.currentTime+.015,d=60/params.tempo*rand(.28,.65),base=hz(root()+harmonicShift+off),o=track(ctx.createOscillator()),m=ctx.createOscillator(),mg=ctx.createGain(),f=ctx.createBiquadFilter(),g=ctx.createGain(),pan=ctx.createStereoPanner();
 o.type='triangle';o.frequency.value=base;m.frequency.value=base*pick([2,3,1.5]);mg.gain.value=base*rand(.015,.07);m.connect(mg).connect(o.frequency);f.type='lowpass';f.Q.value=.7;f.frequency.setValueAtTime(rand(450,850),t);f.frequency.exponentialRampToValueAtTime(190,t+d);g.gain.setValueAtTime(.0001,t);g.gain.exponentialRampToValueAtTime(.20,t+.018);g.gain.exponentialRampToValueAtTime(.0001,t+d);pan.pan.value=rand(-.35,.35);o.connect(f).connect(g).connect(pan).connect(buses.sequence);m.start(t);o.start(t);m.stop(t+d+.03);o.stop(t+d+.03);const clean=o.onended;o.onended=()=>{clean();m.disconnect();mg.disconnect();f.disconnect();g.disconnect();pan.disconnect()};
}
function reverseBuffer(b){let r=ctx.createBuffer(b.numberOfChannels,b.length,b.sampleRate);for(let c=0;c<b.numberOfChannels;c++)r.getChannelData(c).set(b.getChannelData(c).slice().reverse());return r}
let tapeSample=null,tapeOffset=0;function fragment(granular=false,repeat=false){if(!running||!archive.length)return;let item=repeat&&tapeSample?tapeSample:pick(archive);if(repeat&&!tapeSample){tapeSample=item;tapeOffset=rand(0,Math.max(0,item.b.duration-1))}let b=$('reverse').checked?item.r:item.b;let rate=params.speed/100*rand(1-params.instability/400,1+params.instability/400);let length=granular?.035+params.grainSize*.004:.12+params.fragment*.045;length=Math.min(b.duration,length*rate);let offset=repeat?Math.min(tapeOffset,Math.max(0,b.duration-length)):rand(0,Math.max(0,b.duration-length));let duration=length/rate,t=ctx.currentTime+.025;let s=track(ctx.createBufferSource()),g=ctx.createGain(),p=ctx.createStereoPanner();s.buffer=b;s.playbackRate.value=rate;p.pan.value=rand(-.65,.65);let a=granular?.20:.50;g.gain.setValueAtTime(0,t);g.gain.linearRampToValueAtTime(a,t+Math.min(.08,duration*.3));g.gain.setValueAtTime(a,t+Math.max(Math.min(.08,duration*.3),duration*.65));g.gain.linearRampToValueAtTime(0,t+duration);s.connect(g).connect(p).connect(buses[granular?'grain':'voice']);s.start(t,offset,length);s.stop(t+duration+.01)}
const forms=[
 {name:'Submerged',layers:{sub:1,bass:.8,drone:.4,sequence:.15,voice:.8,grain:.6},rhythm:.2,notes:[0,1,7,10]},
 {name:'Signal',layers:{sequence:1.3,sub:.7,metal:.6,voice:.3,impact:.4},rhythm:.85,notes:[0,2,3,7,9]},
 {name:'Apparition',layers:{choir:1.4,strings:1,wall:.65,voice:1,grain:.8,ritual:.4},rhythm:.1,notes:[0,3,7,10,14]},
 {name:'Pressure',layers:{bass:1.3,sub:1,impact:1.2,beat:1,sequence:1.1,wall:.7},rhythm:1,notes:[0,1,6,7,8]},
 {name:'Absence',layers:{voice:.4,grain:.3,drone:.12,ritual:.15},rhythm:0,notes:[0,7]},
 {name:'Fracture',layers:{metal:1.3,ritual:1.1,guitar:.8,sequence:.7,radio:.4,bass:.4},rhythm:.55,notes:[0,2,5,6,11]}];
let form=null,pattern=[0,7,3,null,1],rhythmPattern=[1,0,0,0,1,0,1],sceneTempo=1,nextMutation=0,sceneRhythm=1,sceneNotes=[0,3,7],pulseStep=0;
function makePattern(){let n=pick([5,7,9,11,13,16]);pattern=Array.from({length:n},(_,i)=>i===0?0:Math.random()<.30?null:pick(sceneNotes)+pick([0,0,0,12,-12]));rhythmPattern=Array.from({length:pick([5,7,8,11,13])},(_,i)=>i===0||Math.random()<.25?1:0);seqIndex=0;pulseStep=0;}
function mutate(){if(Math.random()<.5){let i=Math.floor(rand(0,pattern.length));pattern[i]=Math.random()<.25?null:pick(sceneNotes)+pick([0,0,12,-12]);}else if(Math.random()<.5)makePattern();else {let i=Math.floor(rand(0,rhythmPattern.length));rhythmPattern[i]=1-rhythmPattern[i];}nextMutation=ctx.currentTime+rand(3,10)*(1.5-params.evolution/100);$('structure').textContent=`Sequence: ${pattern.map(x=>x===null?'·':x).join(' ')} | ${Math.round(params.tempo*sceneTempo)} BPM`;}
function newScene(){scene++;let options=forms.filter(f=>f!==form&&($('silence').checked||f.name!=='Absence'));form=pick(options);sceneNotes=form.notes;sceneRhythm=form.rhythm;sceneSpace=form.name==='Absence'?.12:1;sceneTempo=rand(.65,1.35);harmonicShift=pick([-5,-2,0,2,3,5,7]);let variation=params.variation/100;sceneBias=Object.keys(buses).map(k=>(1-variation)+variation*(form.layers[k]||0)*rand(.7,1.15));for(let v of voices){if(v.layer==='sub'||v.layer==='bass')v.off=v.layer==='sub'?-12:pick([-12,0,-12]);else v.off=pick(sceneNotes)+ (v.layer==='choir'||v.layer==='strings'?12:0)+pick([0,0,12]);}makePattern();mutate();$('scene').textContent=`Scene ${String(scene).padStart(2,'0')} — ${form.name}`;nextScene=ctx.currentTime+rand(12,32)*(1.6-params.evolution/100);tapeSample=null;}
const eventSpec={sub:[5,16,2,12],bass:[3,12,3,14],drone:[7,23,4,22],strings:[4,15,7,30],guitar:[2,9,5,24],choir:[5,19,6,30],wall:[3,12,6,25],sequence:[3,11,3,18],beat:[2,8,7,24],impact:[1,3,3,16],metal:[1,2,5,24],ritual:[1,2,6,30],radio:[1,2,12,36],voice:[1,4,3,22],grain:[2,8,5,22]};
let events={},eventHistory=[],wasAuto=true;const sustainedKeys=['sub','bass','drone','strings','guitar','choir','wall'];
function logEvent(k){eventHistory.unshift(`${Math.floor(ctx.currentTime)}s / ${k.toUpperCase()}`);eventHistory=eventHistory.slice(0,7);$('eventLog').textContent=eventHistory.join(' · ');try{onEvent({layer:k,time:ctx.currentTime})}catch{}}
function resetEvents(){events={};eventHistory=[];let t=ctx.currentTime;for(const k of Object.keys(eventSpec))events[k]={next:t+rand(.15,5),end:0,amp:0,hit:0,notes:[],index:0};$('scene').textContent='Independent event clocks';$('eventLog').textContent='';}
function eventStart(k,e,t,pace){let [a,b]=eventSpec[k];e.end=t+rand(a,b)*pace;e.amp=rand(1-params.variation/100*.65,1);e.hit=t;e.index=0;e.notes=Array.from({length:pick([3,5,7,9,11])},()=>Math.random()<.22?null:pick([0,3,7,10,12,-5,-12]));// Stable voicings: events vary in timing and intensity, not continuous pitch.
if(k==='metal'||k==='ritual'){let base=hz(root()+pick([7,12,19,24,31]));spectralEvent(k,base,rand(2,7)*pace,k==='metal'?[[1,.4],[1.414,.22],[2.37,.2],[3.17,.12]]:[[1,.5],[2.01,.22],[2.76,.14],[4.12,.08]],.14*e.amp);}if(k==='radio')radioEvent();logEvent(k);}

let surge=null,nextSurge=Infinity;
function planSurge(t){nextSurge=t+rand(45,105)*(100/Math.max(1,params.surgeRate))*.35;}
function beginSurge(t){if(!running||surge||!params.surgePower)return;surge={start:t,duration:rand(12,21),bell:t+.15,voice:t+.4};logEvent('convergence');$('surgeStatus').textContent='Rare moment: convergence';}
function surgeSample(power){if(!archive.length||!params.voice)return;const item=pick(archive.filter(x=>/laugh|lachen|giggle|rire/i.test(x.name)).length?archive.filter(x=>/laugh|lachen|giggle|rire/i.test(x.name)):archive);const b=$('reverse').checked?item.r:item.b;const rate=rand(.72,1.02),length=Math.min(b.duration,rand(1.3,4)*rate),duration=length/rate,t=ctx.currentTime+.025;const source=track(ctx.createBufferSource()),g=ctx.createGain(),p=ctx.createStereoPanner();source.buffer=b;source.playbackRate.value=rate;p.pan.value=rand(-.85,.85);g.gain.setValueAtTime(0,t);g.gain.linearRampToValueAtTime(.32*power*params.voice/100,t+Math.min(.18,duration*.3));g.gain.setValueAtTime(.32*power*params.voice/100,t+duration*.65);g.gain.linearRampToValueAtTime(0,t+duration);source.connect(g).connect(p).connect(buses.surgeVoice);const clean=source.onended;source.onended=()=>{clean();g.disconnect();p.disconnect()};source.start(t,rand(0,Math.max(0,b.duration-length)),length);source.stop(t+duration+.01);}
function updateSurge(t,auto){if(!params.surgePower){surge=null;nextSurge=Infinity;return 0;}if(!Number.isFinite(nextSurge)&&auto&&params.surgeRate)planSurge(t);if(!surge&&auto&&params.surgeRate&&t>=nextSurge)beginSurge(t);if(!surge){$('surgeStatus').textContent='Rare moments: waiting';return 0;}let x=(t-surge.start)/surge.duration;if(x>=1){surge=null;planSurge(t);$('surgeStatus').textContent='Rare moments: dissolving';return 0;}let power=params.surgePower/100,env=Math.min(1,x/.18,(1-x)/.32)*power;if(x<.72&&t>=surge.bell){if(params.surgeBells)spectralEvent('surgeBell',hz(root()+pick([12,19,24])),rand(4,8),[[1,.68],[2,.19],[2.98,.09],[4.12,.025]],.32*power*params.surgeBells/100);surge.bell=t+rand(.9,2.6);}if(x<.72&&t>=surge.voice){surgeSample(power);if(Math.random()<.65)surgeSample(power*.65);surge.voice=t+rand(1.5,3.8);}return Math.max(0,env);}


function tick(){if(!running)return;let t=ctx.currentTime,d=params.density/100,auto=$('auto').checked,pace=1.65-params.evolution/100*1.25;if(!Object.keys(events).length||auto!==wasAuto)resetEvents();wasAuto=auto;let swell=updateSurge(t,auto);
for(const [k,e] of Object.entries(events)){let [, ,lo,hi]=eventSpec[k];if(!params[k]||((k==='voice'||k==='grain')&&!archive.length)){e.amp=0;e.end=0;e.next=t+rand(.2,1);smooth(buses[k].gain,0,.15);continue;}if(auto){if(e.amp&&t>=e.end){e.amp=0;e.next=t+rand(lo,hi)*pace/(.25+d*1.5)*(k==='metal'||k==='ritual'?1.5-params.ritualRate/100:1);}if(!e.amp&&t>=e.next)eventStart(k,e,t,pace);}else{if(!e.amp||t>=e.end)eventStart(k,e,t,pace);e.amp=1;}
let target=params[k]/100*e.amp;if(k==='sub'&&!$('silence').checked)target=Math.max(target,params[k]/100*.16);if(swell&&['sub','bass','choir','wall','strings'].includes(k))target=Math.max(target,params[k]/100*swell*1.6);let isTail=['metal','ritual','radio'].includes(k);smooth(buses[k].gain,isTail?params[k]/100:target,sustainedKeys.includes(k)? 1.15:.09);
if(e.amp&&t>=e.hit){if(k==='sequence'){pattern=e.notes;seqIndex=e.index++;sceneTempo=1;sequenceEvent();e.hit=t+60/params.tempo*pick([.25,.5,.5,.75,1,1.5])*pace;}else if(k==='beat'){percussion(Math.random()<.55);e.hit=t+rand(.18,1.5)*pace;}else if(k==='impact'){impact();e.hit=t+rand(1.2,3.8)*pace;}else if(k==='voice'){fragment(false,$('loop').checked);e.hit=t+rand(1.5,4.5)*pace;}else if(k==='grain'){fragment(true);e.hit=t+rand(.12,.7)*pace;}else e.hit=Infinity;}}
smooth(buses.surgeBell.gain,params.surgePower?1:0,.12);smooth(buses.surgeVoice.gain,params.surgePower&&params.voice?1:0,.12);smooth(master.gain,params.master/100*.65/(1+swell*.25));smooth(wet.gain,params.reverb/100*.9);smooth(send.gain,.8);smooth(filter.frequency,2400,1);for(let v of voices){let drift=Math.sin(t*.12+v.phase)*params.instability*.025;let midi=root()+v.off;if((v.layer==='sub'||v.layer==='bass')&&midi<28)midi+=12;if(v.o.frequency.value!==hz(midi))v.o.frequency.setValueAtTime(hz(midi),t);smooth(v.o.detune,drift,1);smooth(v.g.gain,v.amp*(.8+.2*Math.sin(t*.15+v.phase)),.8);smooth(v.f.frequency,v.cutoff,2);} $('structure').textContent='Active events: '+(Object.entries(events).filter(([k,e])=>e.amp>0&&params[k]>0).map(([k])=>k).join(' / ')||'silence');}

 let pending=null, disposed=false, generation=0;
 async function start(){
 if(disposed) throw new Error('Engine disposed');
 if(running)return;
 if(pending)return pending;
 const token=++generation;
 pending=(async()=>{
 if(!ctx)setup();
 await ctx.resume();
 if(!archive.length){
 const loaded=await Promise.all(audioUrls.map(async (url,i)=>{const response=await fetch(url);if(!response.ok)throw new Error('Audio load failed: '+url);const b=await ctx.decodeAudioData(await response.arrayBuffer());return {name:String(url),b,r:reverseBuffer(b)};}));
 if(token!==generation||disposed)return;archive=loaded;
 }
 if(token!==generation||disposed)return;
 if(!ctx)setup();await ctx.resume();if(running)return;running=true;surge=null;nextSurge=ctx.currentTime+rand(20,40);startLayers();resetEvents();sceneBias=sceneBias.map(()=>1);nextScene=ctx.currentTime+8;nextMutation=ctx.currentTime+3;sceneTempo=1;sceneRhythm=1;harmonicShift=0;sceneSpace=1;form=null;makePattern();nextPulse=ctx.currentTime+1;nextVoice=ctx.currentTime+2;nextGrain=ctx.currentTime+.5;nextTape=ctx.currentTime+1;nextRitual=ctx.currentTime+3;nextRadio=ctx.currentTime+7;nextSequence=ctx.currentTime+2;timer=setInterval(tick,100);tick();
 })();try{await pending;}finally{pending=null;}
 }
 function stop(){generation++;running=false;surge=null;nextSurge=Infinity;clearInterval(timer);if(ctx&&ctx.state!=='closed'){smooth(master.gain,0,.03);for(const n of active){try{n.stop(ctx.currentTime+.15)}catch{}}voices=[];}}
 async function dispose(){stop();disposed=true;if(ctx&&!sharedCtx&&ctx.state!=='closed')await ctx.close();if(analyser)try{analyser.disconnect()}catch{}archive=[];}
 return {start,stop,dispose,triggerSurge:()=>{if(running)beginSurge(ctx.currentTime)},setVolume:value=>{params.master=Math.max(0,Math.min(100,Number(value)||0))},get running(){return running},get status(){return nodes.structure?.textContent||'Idle'}};
}
