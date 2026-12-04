const assert=require('node:assert/strict'); let readSession,readTimer,presetSnapshot; const port={value:'out'},inputSource={value:'in'},sysexID={value:'0'},readButton={},status={},log={},current='Vokal',detailPanel={dataset:{}};
 const presetValueCount=472, valuesPerPacket=50, expectedPackets=Math.ceil(presetValueCount/valuesPerPacket);
 function readCurrentPreset(){
   if(!port.value||!inputSource.value){status.textContent='Önce MIDI giriş ve çıkışını seçin.';return;}
   if(!window.atlasVLSysEx){status.textContent='SysEx köprüsü bulunamadı.';return;}
   if(readSession)return;
   presetSnapshot=null;startReadAttempt(1);
 }
 function startReadAttempt(attempt){
   clearTimeout(readTimer);sysexBuffer=[];
   const id=Math.max(0,Math.min(127,Number(sysexID.value)||0));
   const session={header:null,chunks:new Map(),started:Date.now(),errors:[],attempt,id,port:port.value,source:inputSource.value};readSession=session;readButton.disabled=true;
   status.textContent='Preset okunuyor · deneme '+attempt+'/3 · 0/'+expectedPackets+' paket';
   const request=[0xF0,0x00,0x01,0x38,id,0x6D,0x45,0x00,0x00,0xF7];
   armReadTimeout(session);
   window.atlasVLSysEx(session.port,request).then(()=>{if(readSession===session)log.textContent='TX SysEx 0x45 · deneme '+attempt;}).catch(e=>{if(readSession!==session)return;clearTimeout(readTimer);readSession=null;readButton.disabled=false;status.textContent='SysEx isteği gönderilemedi: '+e.message;});
 }
 function armReadTimeout(session){clearTimeout(readTimer);readTimer=setTimeout(()=>{
   if(readSession!==session)return;
   const missing=Array.from({length:expectedPackets},(_,i)=>i).filter(i=>!session.chunks.has(i));
   log.textContent='Eksik paketler: '+missing.join(', ')+' · '+session.errors.join('; ');
   if(session.attempt<3&&port.value===session.port&&inputSource.value===session.source&&Number(sysexID.value)===session.id){startReadAttempt(session.attempt+1);return;}
   readSession=null;readButton.disabled=false;status.textContent='Kısmi preset: '+session.chunks.size+'/'+expectedPackets+' paket. Eksik: '+missing.join(', ')+'. Pedala veri yazılmadı.';
 },30000);}
 function handleSysEx(a){if(a.length<8||a[0]!==0xF0||a[a.length-1]!==0xF7||a[1]!==0x00||a[2]!==0x01||a[3]!==0x38||a[5]!==0x6D)return;const msg=a[6],data=a.slice(7,-1);if(!readSession||a[4]!==readSession.id||port.value!==readSession.port||inputSource.value!==readSession.source)return;if(msg===0x20){if(data.length<24){readSession.errors.push('Preset header kısa');return;}const number=data[0]*128+data[1],version=data[2]*128+data[3],name=String.fromCharCode(...data.slice(4,19)).replace(/\0.*$/,'').trim(),steps=data[23];readSession.header={number,version,name,steps};armReadTimeout(readSession);if(readSession.chunks.size===expectedPackets){finishPresetRead();return;}status.textContent='Preset başlığı alındı: '+(name||'İsimsiz')+' · veri paketleri bekleniyor…';return;}if(msg===0x21){if(data.length!==202){readSession.errors.push('Beklenmeyen veri uzunluğu: '+data.length);return;}const index=data[0];if(index>=expectedPackets){readSession.errors.push("Geçersiz paket: "+index);return;}const payload=data.slice(1,201),checksum=data[201],sum=payload.reduce((x,y)=>x+y,0)&127;if(sum!==checksum){readSession.errors.push('Paket '+index+' checksum hatalı');return;}const values=[];for(let i=0;i<200;i+=4){let v=(data[i+1]*2097152)+(data[i+2]*16384)+(data[i+3]*128)+data[i+4];if(v>=134217728)v-=268435456;values.push(v);}if(!readSession.chunks.has(index)){readSession.chunks.set(index,values);armReadTimeout(readSession);}const got=readSession.chunks.size;status.textContent='Preset verisi alınıyor… '+got+'/'+expectedPackets+' paket';if(readSession.header&&Array.from({length:expectedPackets},(_,i)=>i).every(i=>readSession.chunks.has(i)))finishPresetRead();return;}if(msg===0x34&&data.length){status.textContent='VoiceLive SysEx bildirimi: '+data[0];}}
 function finishPresetRead(){if(!readSession)return;if(readTimer)clearTimeout(readTimer);const values=[];for(let i=0;i<expectedPackets;i++)values.push(...readSession.chunks.get(i));presetSnapshot={header:readSession.header,values:values.slice(0,presetValueCount),receivedAt:new Date().toISOString(),errors:readSession.errors.slice()};readSession=null;readButton.disabled=false;status.textContent='Preset okundu: '+(presetSnapshot.header?.name||'Aktif preset')+' · 472 parametre · Salt okunur';log.textContent='RX SysEx preset dump · '+expectedPackets+'/'+expectedPackets+' paket · checksum doğrulandı';if(current==='Preset')tab('Preset');else if(detailPanel.dataset.effect)showDetail(detailPanel.dataset.effect);}

function setup(){readSession={id:0,port:'out',source:'in',chunks:new Map(),errors:[]};presetSnapshot=null;}
function packet(msg,data){return [240,0,1,56,0,109,msg,...data,247];}
function header(){handleSysEx(packet(32,Array(24).fill(0)));}
function chunk(i,bad=false){const payload=Array.from({length:50},(_,j)=>[0,0,Math.floor((i*50+j)/128),(i*50+j)%128]).flat();handleSysEx(packet(33,[i,...payload,(payload.reduce((a,b)=>a+b,0)+(bad?1:0))&127]));}
setup();header();for(let i=0;i<9;i++)chunk(i);chunk(0);chunk(9,true);assert.equal(readSession.chunks.size,9);assert.equal(presetSnapshot,null);chunk(9);assert.equal(presetSnapshot.values.length,472);assert.deepEqual(presetSnapshot.values,Array.from({length:472},(_,i)=>i));assert.equal(readSession,null);console.log('Actual parser: 10 packets, duplicate, invalid checksum, 472 ordered values passed');
