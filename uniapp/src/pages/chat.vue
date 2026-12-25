<template>
  <view class="shell">
    <scroll-view v-if="!auth" scroll-y class="grow">
      <view class="login">
        <view class="brand"><text class="seal">书</text> 家书</view>
        <view class="heading">与孩子通信</view>
        <view class="sub">使用孩子的中育账号登录，选择你的身份。</view>
        <view class="roles">
          <button v-for="(name,key) in names" :key="key" :class="{chosen:form.role===key}"
            :disabled="busy" @click="form.role=key">{{name}}</button>
        </view>
        <view class="label">学校代码</view>
        <input class="field" v-model.trim="form.school" placeholder="例如 sxz" :maxlength="64"/>
        <view class="label">中育账号</view>
        <input class="field" v-model.trim="form.username" placeholder="孩子的账号" :maxlength="128"/>
        <view class="label">密码</view>
        <input class="field" v-model="password" password placeholder="中育登录密码" :maxlength="256" @confirm="login"/>
        <view class="remember">
          <switch :checked="remember" color="#206256" @change="remember=$event.detail.value"/>
          <text>保持登录</text>
          <template v-if="remember">
            <input class="field days" type="number" v-model="days" :maxlength="2" placeholder="30"/>
            <text>天</text>
          </template>
        </view>
        <view v-if="remember" class="small">可填 1–90 天。家书服务器会在内存中暂存密码，按需自动登录。退出、到期或服务重启后清除。仅在可信设备上开启。</view>
        <view class="risk">
          <switch :checked="allow" color="#206256" @change="allow=$event.detail.value"/>
          <text>允许学校端使用 HTTP。仅在学校要求时开启，该段连接可能暴露账号和密码。</text>
        </view>
        <button class="primary" :loading="busy" :disabled="busy" @click="login">进入家书</button>
        <view class="foot">{{remember ? "浏览器不保存密码" : "默认最多登录 24 小时，服务器不保存密码"}}</view>
      </view>
    </scroll-view>

    <template v-else-if="note">
      <view class="bar">
        <button class="link" @click="back">‹ 返回</button>
        <view class="name">{{note.title}}</view>
        <button class="link" :disabled="busy||loading" @click="refreshNote()">刷新</button>
      </view>
      <swiper class="grow" :current="page" @change="turnPage($event.detail.current)">
        <swiper-item v-for="(src,i) in pages" :key="i">
          <image class="sheet" mode="aspectFit" :src="src"
            @load="loaded(i,src)" @error="warn('图片加载失败，请重新打开')" @click="zoom(i)"/>
        </swiper-item>
      </swiper>
      <view class="pager">{{page+1}} / {{pages.length}} · 点图片可放大</view>
    </template>

    <template v-else>
      <view class="bar">
        <button v-if="topic" class="link" @click="back">‹</button>
        <text v-else class="seal">书</text>
        <view class="name">{{current?.title || '家书'}}<view class="small">{{auth.role}} · {{form.school}}</view></view>
        <button class="link" :disabled="busy||loading" @click="refresh(false)">刷新</button>
        <button class="link muted" :disabled="busy" @click="logout">退出</button>
      </view>
      <view class="hint">家书 / {{auth.role}} · 点开笔记回复，每条消息新增一页</view>
      <scroll-view class="grow" scroll-y :scroll-into-view="anchor">
        <view v-if="!children.length" class="empty">{{loading?'正在读取…':'还没有消息'}}</view>
        <view v-for="m in children" :key="m.id" class="row" :class="{mine:own(m)&&!m.folder}">
          <view class="meta">{{m.folder?'历史目录':sender(m)}} · {{stamp(m.time)}}{{m.pageCount?' · '+m.pageCount+' 页':''}}</view>
          <view class="bubble" :class="{folder:m.folder}" @click="open(m)">
            <text v-if="unread(m)" class="star">★ </text>{{body(m)}}<text v-if="m.folder">　›</text>
          </view>
        </view>
        <view id="end" style="height:18px"/>
      </scroll-view>
    </template>
    <template v-if="auth">
      <view v-if="photo" class="preview">
        <image :src="photo" mode="aspectFit" style="height:130px;width:65%"/>
        <button class="link" :disabled="busy" @click="photo=''">取消</button>
      </view>
      <view class="composer">
        <button class="link" :disabled="busy" @click="choose">图片</button>
        <input v-if="!photo" v-model="draft" :disabled="busy" :maxlength="60" :placeholder="note?'回复到本笔记的新一页…':'写第一条消息，新建会话…'" @confirm="send"/>
        <text v-else class="name">【图片】</text>
        <button class="primary send" :disabled="busy||(!draft.trim()&&!photo)" @click="send">{{busy?'请稍候':note?'回复':'新会话'}}</button>
      </view>
    </template>
    <view v-if="notice && auth" class="notice" @click="notice=''">{{notice}}</view>
    <view v-if="error" class="error" @click="error=''">{{error}}　×</view>
  </view>
</template>
<script setup>
import { ref, computed, nextTick } from 'vue'
import { onShow, onHide, onUnload, onBackPress } from '@dcloudio/uni-app'

let base = import.meta.env.VITE_JIASHU_URL || ''
// #ifdef H5
base = location.origin
// #endif
const secure = /^https:\/\/[^/?#@]+$/.test(base) || /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(base)
const prefix = 'jiashu:' + base + ':'
const read = k => uni.getStorageSync(prefix+k)
const save = (k,v) => uni.setStorageSync(prefix+k,v)
const names = {dad:'爸爸', mom:'妈妈'}
const form = ref(read('form') || {school:'',username:'',role:'dad'})
const remember=ref(!!read('days')), days=ref(String(read('days') || 30))
const password=ref(''), allow=ref(false), auth=ref(read('auth')||null)
const loading=ref(false), busy=ref(false), error=ref(''), all=ref([]), topic=ref(''), anchor=ref('')
const draft=ref(''), photo=ref(''), note=ref(null), pages=ref([]), page=ref(0)
const readKey=()=>JSON.stringify([form.value.school,form.value.username,auth.value.folder,auth.value.role])
const seen=ref(auth.value ? read(readKey())||{} : {})
const current=computed(()=>all.value.find(m=>m.id===topic.value))
const children=computed(()=>all.value.filter(m=>m.topic===topic.value))
const sender=m=>m.title.match(/^(爸爸|妈妈)[：:]/)?.[1] || '孩子'
const own=m=>sender(m)===auth.value.role
const body=m=>m.title.replace(/^(爸爸|妈妈)[：:]/,'')
const stamp=t=>t.replace('T',' ').slice(0,16)||'时间未知'
const pageKey=m=>'page:'+m.id
let scanOffset=0
const unreadIds=computed(()=>{
  const parents=new Map(all.value.map(m=>[m.id,m.topic]))
  const ids=new Set()
  for(const m of all.value) if(m.lastIncoming!==undefined
      ? !!m.lastIncoming && seen.value[pageKey(m)]!==m.lastIncoming
      : !own(m)&&seen.value[m.id]!==m.version){
    for(let id=m.id; id&&!ids.has(id); id=parents.get(id)) ids.add(id)
  }
  return ids
})
const unread=m=>unreadIds.value.has(m.id)
function mark(m){
  seen.value[m.id]=m.version
  if(m.lastIncoming!==undefined)seen.value[pageKey(m)]=m.lastIncoming
  save(readKey(),seen.value)
}
function warn(msg){error.value=msg}
let retry, timer, seq=0, hideNotice
const notice=ref('')
function banner(text){
  notice.value=text
  clearTimeout(hideNotice)
  hideNotice=setTimeout(()=>notice.value='',4500)
}
function clear(){
  seq++; loading.value=false
  uni.removeStorageSync(prefix+'auth')
  auth.value=null; all.value=[]; pages.value=[]; note.value=null
  topic.value=''; draft.value=''; photo.value=''; retry=null; allow.value=false
}
function request(path,method='GET',data,file){
  return new Promise((resolve,reject)=>{
    if(!secure) return reject(Error('请使用 HTTPS 家书服务地址'))
    const token=auth.value?.token
    const options={
      url:base+'/api/'+path, timeout:120000,
      header:token?{Authorization:'Bearer '+token}:{},
      success(res){
        if(token!==auth.value?.token) return reject(Error('会话已切换'))
        let body=res.data
        if(typeof body==='string'){try{body=JSON.parse(body)}catch{body=null}}
        if(res.statusCode===401 && token) clear()
        if(!body||res.statusCode!==200) return reject(Error(typeof body?.detail==='string'?body.detail:'服务请求失败，请刷新核对'))
        resolve(body)
      },
      fail(){reject(Error('连接失败或超时，请刷新核对后重试'))}
    }
    if(file) uni.uploadFile({...options,name:'photo',filePath:file,formData:data})
    else uni.request({...options,method,data})
  })
}
async function run(task){
  if(busy.value)return
  busy.value=true; error.value=''
  try{await task()}catch(e){warn(e.message)}finally{busy.value=false}
}
function login(){run(async()=>{
  const fields={...form.value}
  if(!fields.school||!fields.username||!password.value) throw Error('请填写学校、账号和密码')
  const duration = remember.value ? Number(days.value) : null
  if (remember.value && (!Number.isInteger(duration) || duration < 1 || duration > 90)) {
    throw Error('保持登录时间请填写 1 至 90 的整数天数')
  }
  const result=await request('login','POST',{...fields,password:password.value,allow_http:allow.value,remember_days:duration})
  save('days',duration || 0)
  form.value=fields;password.value='';auth.value=result
  save('form',fields);save('auth',result);seen.value=read(readKey())||{}
  await refresh(true)
})}
function logout(){uni.showModal({title:'退出登录？',content:'未发送的草稿将清除。',success:r=>{
  if(r.confirm)run(async()=>{try{await request('session','DELETE')}finally{clear()}})
}})}
async function bottom(){anchor.value=''; await nextTick();anchor.value='end'}
// Match each component separately so folders in different branches stay distinct.
function replacementTopic(id, previous, rows) {
  const folders = new Map(previous.filter(m => m.folder).map(m => [m.id, m]))
  const path = []
  while (id) {
    const folder = folders.get(id)
    if (!folder || path.length >= 64) return ''
    path.unshift(folder.title)
    id = folder.topic
  }
  let parent = ''
  for (const name of path) {
    const matches = rows.filter(m => m.folder && m.topic === parent && m.title === name)
    if (matches.length !== 1) return ''
    parent = matches[0].id
  }
  return parent
}
function resolveTopic(rows) {
  const id = topic.value
  if (!id || rows.some(m => m.folder && m.id === id)) return id
  return replacementTopic(id, all.value, rows)
}
async function refresh(scroll){
  const n=++seq
  loading.value=true
  try{
    const rows=await request('messages?scan='+scanOffset)
    if(n!==seq)return
    const total=rows.filter(m=>!m.folder).length
    scanOffset=total>12?(scanOffset+12)%total:0
    const prev=new Map(all.value.map(m=>[m.id,m]))
    for(const m of rows){
      const old=prev.get(m.id)
      if(old && old.version===m.version && m.pageCount===undefined){
        m.lastIncoming=old.lastIncoming
        m.pageCount=old.pageCount
      }
      if(m.lastIncoming && old && old.lastIncoming!==undefined && old.lastIncoming!==m.lastIncoming) banner('收到新页 · '+m.title)
    }
    const next = resolveTopic(rows)
    error.value=''
    if (next !== topic.value) {
      if (!next && (photo.value || draft.value)) {
        warn('找不到唯一的原话题，草稿已保留。请在平板核对目录后刷新')
        return
      }
      topic.value = next
      if (!next) warn('话题已变化，请重新选择收件目录')
    }
    all.value=rows
    if(scroll) await bottom()
  }catch(e){if(n===seq||!auth.value)warn(e.message)}
  finally{if(n===seq)loading.value=false}
}
function choose(){uni.chooseImage({count:1,sourceType:['album'],sizeType:['compressed'],
  success:r=>{photo.value=r.tempFilePaths[0]}
})}
function send(){run(async()=>{
  const file=photo.value,text=draft.value.trim()
  if(!file&&!text)return
  const target=note.value?.id || ''
  if (!target && topic.value) {
    const rows = await request('messages')
    const next = resolveTopic(rows)
    if (!next) throw Error('找不到唯一的原话题，请核对目录后刷新')
    topic.value = next
    all.value = rows
  }
  const key=JSON.stringify([topic.value,target,file||text,!!file])
  if(retry?.key!==key)retry={key,nonce:Date.now()+'-'+Math.random().toString(36).slice(2).padEnd(10,'0')}
  const data={topic:topic.value,note:target,nonce:retry.nonce}
  if(!file)data.text=text
  const sent=await request(file?'image':'text','POST',data,file)
  retry=null
  if(file)photo.value=''
  else draft.value=''
  if(target) {await loadPages(note.value,true);return}
  await refresh(true)
  const created=all.value.find(m=>m.id===sent.id)
  if(created) await loadPages(created,true)
})}
function navigate(id){
  if(photo.value||draft.value){warn('请先发送或清除当前草稿');return false}
  topic.value=id;bottom();return true
}
function open(m){run(async()=>{
  if(m.folder){if(navigate(m.id))mark(m);return}
  if(photo.value||draft.value)throw Error('请先发送或清除当前草稿')
  await loadPages(m,true)
})}
async function loadPages(m, jump=false){
  const details=await request('pages/'+encodeURIComponent(m.id)+'?detail=true')
  if(!details.length) throw Error('正文尚未同步，请稍后重试')
  const incoming=details.filter((p,i)=>p.author!==form.value.role&&(i>0||!own(m)))
  const last=incoming[incoming.length-1]?.id || ''
  if(!jump && last && m.lastIncoming!==last) banner('收到新页 · '+m.title)
  const follow=jump||page.value>=pages.value.length-1
  m.lastIncoming=last
  m.pageCount=details.length
  pages.value=details.map(p=>p.url)
  page.value=follow?details.length-1:Math.min(page.value,details.length-1)
  note.value=m
}
function refreshNote(){run(async()=>{if(note.value)await loadPages(note.value)})}
function loaded(i,src){if(note.value&&pages.value[i]===src&&i===pages.value.length-1&&page.value===i)mark(note.value)}
function turnPage(i){
  page.value=i
  if(note.value && i===pages.value.length-1)mark(note.value)
}
function zoom(i){uni.previewImage({urls:pages.value,current:pages.value[i]})}
function back(){
  if(busy.value)return true
  error.value=''
  if(note.value){
    if(photo.value||draft.value){warn('请先发送或清除当前草稿');return true}
    note.value=null;pages.value=[];bottom();return true
  }
  if(topic.value){navigate(current.value?.topic||'');return true}
  return false
}
onBackPress(back)
function stop(){clearInterval(timer)}
onHide(stop);onUnload(stop)
onShow(()=>{
  stop()
  if(auth.value&&!busy.value)note.value?refreshNote():refresh(true)
  timer=setInterval(()=>{if(auth.value&&!busy.value&&!loading.value)note.value?refreshNote():refresh(false)},180000)
})
</script>
<style scoped>
.shell { height:100vh;height:100dvh;max-width:580px;margin:auto;display:flex;flex-direction:column;box-sizing:border-box;padding-top:max(var(--status-bar-height),env(safe-area-inset-top));padding-bottom:env(safe-area-inset-bottom); }
.grow { flex:1;height:0;min-height:0 }
.login { padding:36px 26px }
.brand,.bar,.roles,.risk,.composer,.preview { display:flex;align-items:center;gap:10px }
.brand { font-weight:600;letter-spacing:3px;color:#206256 }
.seal { background:#aa4935;color:white;padding:5px 8px;border-radius:6px;font:22px serif;letter-spacing:0 }
.heading { font-size:30px;font-weight:700;margin:32px 0 8px }
.sub,.small,.foot,.empty,.meta,.muted { color:#687871;font-size:14px }
.roles { margin:24px 0 20px }
.roles button { flex:1;background:#ebe9e0;color:#54665c;font-size:16px;border-radius:12px }
.roles .chosen,.primary { background:#206256;color:white;border-radius:12px }
.label { margin:16px 0 6px;font-size:14px;font-weight:600 }
.field,.composer input { background:white;border:1px solid #dedfd6;border-radius:11px;height:46px;padding:0 14px;font-size:16px }
.remember { display:flex;align-items:center;gap:10px;margin:16px 0 8px }
.days { width:54px;text-align:center;padding:0;height:38px }
.risk { margin:20px 0;color:#6e6a59;font-size:13px;line-height:1.55 }
.foot,.empty,.pager { text-align:center;padding:20px 0;font-size:13px }
.empty { margin-top:20vh }
.bar,.composer,.preview { background:#fffefa;padding:12px 16px }
.name { flex:1;min-width:0;font-size:18px;font-weight:650;max-height:22vh;overflow:auto;overflow-wrap:anywhere }
.small { margin-top:4px;font-weight:400 }
.link { margin:0;background:transparent;color:#206256;font-size:15px;padding:0 6px }
.notice {position:fixed;left:5%;right:5%;top:calc(env(safe-area-inset-top) + 8px);z-index:12;background:#206256;color:white;padding:14px;border-radius:14px;overflow-wrap:anywhere}
.hint { padding:10px 14px;background:#e4ede6;color:#396356;font-size:13px;text-align:center }
.row { display:flex; flex-direction:column;align-items:flex-start;margin:18px 16px 0 }
.mine { align-items:flex-end }
.meta { font-size:12px;margin:0 3px 6px }
.bubble { max-width:80%;padding:12px 16px;border-radius:4px 16px 16px;background:white;line-height:1.6;overflow-wrap:anywhere }
.mine .bubble { border-radius:16px 4px 16px 16px;background:#206256;color:white }
.folder { background:#f3e8cd;color:#70532a }
.star,.error { color:#b3332e }
.error { background:#ffebe4;padding:12px 18px;font-size:14px }
.composer input { flex:1;min-width:0 }
.send { margin:0;font-size:15px }
.sheet { width:100%;height:100% }
</style>
