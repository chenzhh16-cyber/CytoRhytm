"use strict";
const $ = s => document.querySelector(s);
const $$ = s => [...document.querySelectorAll(s)];
const root = document.documentElement;
const locales = globalThis.CYTORHYTM_I18N;
const rotor = $("#rotor"), viewer = $("#viewer"), shot = $("#shot");
const slides = ["board", "gating", "color-clusters", "population", "statistics", "cycle"];
const step = 360 / slides.length;
const wrap = i => (i % slides.length + slides.length) % slides.length;
const events = Uint8Array.from(atob(window.CYTO_EVENTS), c => c.charCodeAt(0));
const charts = [$("#umap"), $("#scatter")];
let page = 0, lang, copy, tube = 0, cluster = 0;
const colors = () => {
  const css = getComputedStyle(root);
  return [1,2,3,4].map(i => css.getPropertyValue("--c"+i));
};

function canvasContext(canvas) {
  const dpr = Math.min(devicePixelRatio || 1, 2);
  const w = canvas.clientWidth, h = canvas.clientHeight;
  canvas.width = Math.round(w*dpr);
  canvas.height = Math.round(h*dpr);
  const ctx = canvas.getContext("2d");
  ctx.scale(dpr,dpr);
  return {ctx,w,h};
}

// An ornamental scatter band around the index marks. Only the two plots below
// encode measured coordinates from the synthetic dataset.
function drawRim() {
  const {ctx,w} = canvasContext($("#rim"));
  const palette = colors();
  let seed = 531;
  const random = () => (seed = seed * 16807 % 2147483647) / 2147483647;
  const noise = () => random() + random() + random() + random() - 2;
  ctx.translate(w/2,w/2);
  ctx.scale(w/1000,w/1000);
  ctx.strokeStyle = ctx.fillStyle = getComputedStyle(root).color;
  for (let i=0; i<360; i++) {
    ctx.globalAlpha = i%30===0 ? .42 : i%5===0 ? .23 : .12;
    ctx.lineWidth = i%30===0 ? 1.45 : .85;
    ctx.beginPath();
    ctx.moveTo(489,0);
    ctx.lineTo(i%30===0 ? 466 : i%5===0 ? 471 : 480,0);
    ctx.stroke();
    if (i%30===0) {
      ctx.beginPath(); ctx.arc(459,0,2.5,0,Math.PI*2); ctx.fill();
    }
    ctx.rotate(Math.PI/180);
  }
  for (let i=0; i<15500; i++) {
    const t = random()*Math.PI*2;
    const wave = Math.sin(5*t + .45);
    const r = 430 + wave*8 + noise()*(5 + 16*Math.pow(Math.cos(3*t+.45),4));
    const size = .35 + random()*1.15;
    ctx.fillStyle = palette[[0,2,3,1,0,2,3,1][Math.floor(8 * (t/(2*Math.PI)+1+noise()*.015)%8)]];
    ctx.globalAlpha = .24 + random()*.55;
    ctx.beginPath(); ctx.arc(Math.cos(t)*r,Math.sin(t)*r,size,0,Math.PI*2); ctx.fill();
  }
}

const thumbs = slides.map((name,i) => {
  const thumb = document.createElement("button");
  thumb.className = "thumb";
  const image = new Image();
  image.src = "assets/"+name+".png";
  image.alt = "";
  image.draggable = false;
  thumb.append(image);
  rotor.append(thumb);
  thumb.onclick = () => { show(i); $("#mac").scrollIntoView(); };
  const dot = document.createElement("button");
  dot.onclick = () => show(i);
  $("#dots").append(dot);
  return thumb;
});
const dots = $$("#dots button");
function rotate(degrees) {
  rotor.style.transform = "rotate("+degrees+"deg)";
  thumbs.forEach((el,i) => {
    const angle = 180 + i*step;
    el.style.setProperty("--a",angle+"deg");
    el.style.setProperty("--tilt",(-angle-degrees+Math.sin((angle+degrees)*Math.PI/90)*13)+"deg");
  });
}
let rotation = 0;
function show(i) {
  const distance = wrap(i-page);
  rotation -= (distance > slides.length/2 ? distance-slides.length : distance) * step;
  page = wrap(i);
  rotate(rotation);
  const [label,title,body] = copy.slides[page];
  $("#feature").textContent = title;
  $("#feature-body").textContent = body;
  shot.src = thumbs[page].firstChild.src;
  shot.alt = label;
  viewer.querySelector("img").src = shot.src;
  viewer.querySelector("img").alt = label;
  dots.forEach((el,n) => el.setAttribute("aria-pressed",n===page));
}
$("#back").onclick = () => show(page-1);
$("#next").onclick = () => show(page+1);
$("#zoom").onclick = () => viewer.showModal();
viewer.onclick = e => { if(e.target===viewer || e.target.closest("button")) viewer.close(); };
viewer.onclose = () => $("#zoom").focus({preventScroll:true});
function moveWithKeys(e) {
  if(e.key==="ArrowLeft" || e.key==="ArrowRight") {
    e.preventDefault();
    show(page+(e.key==="ArrowLeft" ? -1 : 1));
  }
}
viewer.onkeydown = $(".gallery").onkeydown = rotor.onkeydown = moveWithKeys;

// Rotate one sector at most for a single drag. Let ordinary vertical swipes
// and scroll wheels keep their native page behavior.
function swipe(surface, dial) {
  let drag, moved = false;
  surface.addEventListener("pointerdown", e => {
    if (!e.isPrimary || e.button!==0) return;
    const box = surface.getBoundingClientRect();
    const dx=e.clientX-box.left-box.width/2, dy=e.clientY-box.top-box.height/2;
    drag = {id:e.pointerId, x:e.clientX, y:e.clientY, dx,dy, offset:0};
    moved = false;
  });
  surface.addEventListener("pointermove", e => {
    if(!drag || drag.id!==e.pointerId) return;
    const x=e.clientX-drag.x, y=e.clientY-drag.y;
    if (!moved && Math.hypot(x,y)<6) return;
    moved = true;
    surface.setPointerCapture(e.pointerId);
    if (dial) {
      surface.classList.add("dragging");
      const {dx,dy}=drag;
      const angle = Math.atan2(dx*y-dy*x, dx*(dx+x)+dy*(dy+y))*180/Math.PI;
      drag.offset = Math.max(-1,Math.min(1,angle/step));
      rotate(rotation+drag.offset*step);
    } else drag.offset = x / Math.min(230,surface.clientWidth*.7);
  });
  function finish(e) {
    if (!drag || drag.id!==e.pointerId) return;
    surface.classList.remove("dragging");
    if (moved) show(page-(e.type==="pointercancel" || Math.abs(drag.offset)<.18 ? 0 : Math.sign(drag.offset)));
    drag=null;
  }
  surface.addEventListener("pointerup",finish);
  surface.addEventListener("pointercancel",finish);
  surface.addEventListener("click",e=>{
    if(moved && e.detail) {e.stopImmediatePropagation();e.preventDefault();}
    moved=false;
  },true);
}
swipe(rotor,true);
swipe($("#zoom"),false);

// Keep both scatter plots on the original shared bounds even for one tube.
const tubeButtons = $$("#tubes button"), clusterButtons = $$("#clusters button");
tubeButtons.forEach((b,i)=>b.onclick=()=>{tube=i; plot();});
clusterButtons.forEach((b,i)=>b.onclick=()=>{cluster=cluster===i?0:i; plot();});
const inTube = i => tube===0 || 1+(events[i+4]>>2)===tube;
const group = i => (events[i+4]&3)+1;
function project(i,axis,w,h) {
  const size = axis===0 ? Math.min(w,1.45*h) : w;
  return [w/2 + (events[i+axis]/255-.5)*size*.90, h/2 - (events[i+axis+1]/255-.5)*(axis===0?size:h)*.90];
}
function plot() {
  const palette=colors(), dim=getComputedStyle(root).color;
  $$("#clusters i").forEach((el,i)=>el.style.background=palette[i]);
  tubeButtons.forEach((b,i)=>b.setAttribute("aria-pressed",i===tube));
  clusterButtons.forEach((b,i)=>b.setAttribute("aria-pressed",i===cluster));
  let total=0, n=0;
  const active=[], faded=[];
  for(let i=0;i<events.length;i+=5) {
    if(!inTube(i)) continue;
    total++;
    if(!cluster || group(i)===cluster) {active.push(i);n++;}
    else faded.push(i);
  }
  charts.forEach((el,index)=>{
    const {ctx,w,h}=canvasContext(el);
    const r=Math.min(1.22,Math.max(.58,w/370));
    for(const batch of [faded,active]) {
      ctx.globalAlpha = batch===faded ? .09 : .82;
      for (const i of batch) {
        const [x,y]=project(i,index*2,w,h);
        ctx.fillStyle=batch===faded ? dim : palette[group(i)-1];
        ctx.beginPath();ctx.arc(x,y,r,0,Math.PI*2);ctx.fill();
      }
    }
  });
  const number = v=>v.toLocaleString(lang);
  $("#count").textContent = (cluster?"C"+cluster+" · "+number(n)+" / ":"")+number(total)+" "+copy.events+
    (cluster?" · "+(100*n/total).toLocaleString(lang,{maximumFractionDigits:1})+"%":"");
}
charts.forEach((el,index)=>el.onclick=e=>{
  let best=16**2, match=0;
  for(let i=0;i<events.length;i+=5) {
    if(!inTube(i)) continue;
    const [x,y]=project(i,index*2,el.clientWidth,el.clientHeight);
    const d=(x-e.offsetX)**2+(y-e.offsetY)**2;
    if(d<best) { best=d; match=group(i); }
  }
  cluster=match===cluster ? 0 : match;
  plot();
});

function closeMenu() {
  $("#sections").classList.remove("open");
  $("#menu").setAttribute("aria-expanded","false");
}
$("#menu").onclick=()=>$("#menu").setAttribute("aria-expanded",$("#sections").classList.toggle("open"));
document.addEventListener("click",e=>{ if(!e.target.closest("#menu"))closeMenu(); });
document.addEventListener("keydown",e=>{ if(e.key==="Escape") closeMenu(); });
$("#theme").onclick=()=>{
  root.dataset.theme=root.dataset.theme==="dark" ? "light" : "dark";
  preference("theme",root.dataset.theme);
  drawRim(); plot();
};
function translate(value) {
  lang=value;
  copy=locales[lang];
  root.lang=lang;
  const meta=globalThis.CYTORHYTM_METADATA(lang,new URLSearchParams(location.search).get("lang")===lang);
  document.title=copy.title;
  $('link[rel="canonical"]').href=meta.url;
  $('meta[property="og:url"]').content=meta.url;
  $('meta[property="og:title"]').content=copy.title;
  $$('meta[name="description"],meta[property="og:description"]').forEach(el=>el.content=copy.metaDesc);
  $('script[type="application/ld+json"]').textContent=meta.json;
  $("#rosetta").href=meta.appleUrl;
  $$("[data-lab]").forEach(a=>a.href=meta.labUrl);
  const labImage=$(".lab-shot img");
  labImage.alt=copy.labAlt;
  labImage.src=meta.labImage;
  $("#lang").value=lang;
  $$("[data-t]").forEach(el=>el.textContent=copy[el.dataset.t]);
  $$("[data-label]").forEach(el=>el.setAttribute("aria-label",copy[el.dataset.label]));
  thumbs.forEach((el,i)=>{
    el.title=copy.slides[i][0];
    el.setAttribute("aria-label",el.title);
    dots[i].setAttribute("aria-label",el.title);
  });
  show(page); plot();
}
$("#lang").onchange=e=>{
  preference("lang",e.target.value);
  const url=new URL(location.href);
  if (url.protocol!=="file:") {
    url.searchParams.set("lang",e.target.value);
    history.replaceState(null,"",url);
  }
  translate(e.target.value);
};
if (window.CYTO_RELEASE) {
  $("[data-download]").href=window.CYTO_RELEASE.download;
  $("[data-version-source]").href=window.CYTO_RELEASE.source;
}
if (window.CYTO_REPO) {
  $$("[data-preview]").forEach(a=>a.hidden=true);
  $$("[data-repo]").forEach(a=>{
    a.href=window.CYTO_REPO+a.dataset.repo;
    a.hidden=false;
  });
}
const browserLang=navigator.language;
const autoLang=/^zh-(TW|HK|MO|Hant)/i.test(browserLang)?"zh-Hant":/^zh/i.test(browserLang)?"zh-Hans":/^es/i.test(browserLang)?"es":"en";
translate([new URLSearchParams(location.search).get("lang"),preference("lang"),autoLang].find(k=>Object.hasOwn(locales,k)));
const resize = new ResizeObserver(()=>{drawRim();plot();});
resize.observe($("#rim"));
resize.observe(charts[0]);
