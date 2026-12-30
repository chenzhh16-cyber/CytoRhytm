// npm install --no-save playwright, then run node website/check.cjs with Google Chrome installed.
const {chromium} = require("playwright");
const path = require("node:path");
const {pathToFileURL} = require("node:url");
const assert = require("node:assert/strict");

async function test() {
  const browser = await chromium.launch({channel:"chrome",headless:true});
  try {
    const p = await browser.newPage({locale:"zh-CN",reducedMotion:"reduce",colorScheme:"light"});
    const errors = [];
    p.setDefaultTimeout(4000);
    p.on("pageerror",err=>errors.push(err.message));
    await p.route("**/*",r=>r.request().url().startsWith("file:") ? r.continue() : r.abort());
    const url = pathToFileURL(path.join(__dirname,"cytorhytm","index.html")).href;
    await p.goto(url);
    await p.waitForFunction(()=>document.querySelectorAll("#dots button").length===6);
    const repo = await p.evaluate(()=>window.CYTO_REPO);
    assert.equal(await p.locator('[data-download], [data-version-source], a[href*=".zip"], a[href*="downloads.labrhytm.com"]').count(),0);
    assert.match(await p.textContent(".platform"), /macOS 14\+/);
    assert.equal(repo,"https://github.com/chenzhh16-cyber/CytoRhytm");
    assert.equal(await p.getAttribute(".actions .pill","href"),repo);
    assert.equal(await p.getAttribute(".actions .more","href"),"#silicon");
    const source = JSON.parse(await p.textContent('script[type="application/ld+json"]')).mainEntity;
    assert.equal(source.runtimePlatform, "macOS 14+ on Apple silicon");
    assert.equal(source.downloadUrl, undefined);
    const checkLinks = async base => {
      assert.deepEqual(await p.locator("[data-repo]:not([hidden])").evaluateAll(ls=>ls.map(l=>l.href)),
        base?[base,base,base+"/blob/main/docs/benchmarks.md",base]:[]);
      assert.equal(await p.locator("[data-preview]:visible").count(),base?0:2);
      assert.equal(await p.locator("footer a").first().getAttribute("href"),"https://opensource.org/license/gpl-3.0");
      assert.equal(await p.locator("footer a").first().textContent(),"GPL-3.0-only");
    };
    await checkLinks(repo);
    const promises = {en:"Free and open source, forever.",es:"Gratis y de código abierto para siempre.","zh-Hant":"永久免費，永久開源。","zh-Hans":"永久免费，永久开源。"};
    const free = {en:"no subscription",es:"sin suscripción","zh-Hant":"無需訂閱","zh-Hans":"无需订阅"};
    const regions = {en:"en-us",es:"es-es","zh-Hant":"zh-tw","zh-Hans":"zh-cn"};
    assert.ok(await p.evaluate(()=>Array.from(document.querySelectorAll(".thumb img")).every(el=>el.complete&&el.naturalWidth>0)));
    const screens = [[1440,900],[1421,850],[1331,800],[1280,720],[1231,800],[1121,800],[1051,800],[1024,768],[921,700],[768,1024],[651,850],[461,850],[390,844],[376,780],[351,780],[320,568]];
    for (const [width,height] of screens) {
      await p.setViewportSize({width,height});
      for (const lang of ["en","es","zh-Hant","zh-Hans"]) {
        await p.selectOption("#lang",lang);
        assert.ok((await p.locator(".local-link").textContent()).includes(promises[lang]));
        assert.ok((await p.getAttribute("meta[name=description]","content")).includes(promises[lang]));
        assert.ok((await p.locator('[data-t="freeA"]').textContent()).includes(free[lang]));
        assert.match(await p.locator('[data-t="openBody"]').textContent(),/GNU GPLv3/);
        assert.match(await p.locator('[data-t="brandTerms"]').textContent(),/GPLv3/);
        assert.equal(await p.locator('footer a[href="#brand"]').textContent(),await p.locator("#brand-title").textContent());
        assert.equal(await p.getAttribute("#rosetta","href"),"https://support.apple.com/"+regions[lang]+"/102527");
        assert.equal(await p.getAttribute(".lab-shot img","src"),"assets/labrhytm-"+(lang.startsWith("zh")?"zh":"en")+".png");
        assert.deepEqual(await p.locator("[data-lab]").evaluateAll(ls=>ls.map(l=>l.href)),Array(4).fill("https://labrhytm.com/?lang="+lang));
        if (lang==="zh-Hans" || lang==="en") assert.equal(await p.locator('[data-t="openTitle"]').textContent(),
          lang==="en"?"Built on open science. Shared with those who respect it.":"源于开放科学，与尊重开放科学的人共享。");
        for (const theme of ["light","dark"]) {
          const result = await p.evaluate(()=>{
            const rect=sel=>document.querySelector(sel).getBoundingClientRect();
            const title=rect("h1"), hub=rect(".hub");
            const root=document.documentElement;
            return [root.lang,root.dataset.theme,root.scrollWidth-root.clientWidth,
              title.width<=hub.width && title.top>=hub.top,
              [...document.querySelectorAll("[data-t]")].every(el=>el.textContent.trim().length>0 && el.textContent!=="undefined"),
              [...document.querySelectorAll("[data-label]")].every(el=>el.getAttribute("aria-label")!=="undefined"),
              rect(".controls").right<=innerWidth && rect("#nav-labrhytm").width>60 &&
              rect("#nav-labrhytm").left>rect(".brand").right &&
              rect(".controls").left>rect("#nav-labrhytm").right,
              rect(".local-link").bottom<rect(".actions").top && rect(".platform").bottom<hub.bottom && rect(".actions").width<=hub.width &&
              rect(".actions .pill").width>0 && rect(".actions .more").width>0 && rect(".actions .pill").right<rect(".actions .more").left,
              rect("nav").width===0 || (rect("nav").left>=rect("#nav-labrhytm").right+12 &&
                rect("nav").right+12<=rect(".controls").left && [...document.querySelectorAll("nav a")].every(a=>a.offsetHeight<31))];
          });
          assert.deepEqual(result,[lang,theme,0,true,true,true,true,true,true],width+"px "+JSON.stringify(result));
          await p.click("#theme");
        }
      }
    }
    console.log(screens.length*8,"viewport, language and theme checks passed");
    await p.locator(".lab-shot").scrollIntoViewIfNeeded();
    await p.locator(".lab-shot img").evaluate(img=>img.decode());
    await p.click(".local-link");
    assert.equal(new URL(p.url()).hash,"#local");
    await p.setViewportSize({width:390,height:844});
    for(const lang of ["en","es","zh-Hant","zh-Hans"]) {
      await p.selectOption("#lang",lang);
      for(const item of await p.locator(".questions details").all()) {
        const trigger=item.locator("summary");
        await trigger.focus();
        await p.keyboard.press("Enter");
        assert.ok(await item.locator("p").first().isVisible());
        assert.equal(await p.evaluate(()=>document.documentElement.scrollWidth),390);
        await trigger.click();
        assert.equal(await item.getAttribute("open"),null);
      }
    }
    await p.click("#menu");
    await p.click('nav a[href="#mac"]');
    assert.equal(await p.getAttribute("#menu","aria-expanded"),"false");
    await p.setViewportSize({width:1360,height:840});
    await p.click(".brand");
    await p.locator(".thumb").nth(2).click();
    assert.match(await p.getAttribute("#shot","src"),/color-clusters.png/);
    const sources = new Set();
    for(let n=0;n<6;n++) {
      sources.add(await p.getAttribute("#shot","src"));
      await p.click("#next");
    }
    assert.equal(sources.size,6);
    await p.click("#zoom");
    await p.keyboard.press("ArrowRight");
    assert.match(await p.getAttribute("dialog img","src"),/population.png/);
    await p.keyboard.press("Escape");
    await p.click("#back");
    await p.click(".brand");
    const center=await p.locator(".dial").boundingBox();
    const dragX=center.x+.5*center.width, dragY=center.y+.8*center.height;
    await p.mouse.move(dragX,dragY); await p.mouse.down();
    await p.mouse.move(dragX+260,dragY-180,{steps:16}); await p.mouse.up();
    assert.match(await p.getAttribute("#shot","src"),/population.png/);
    await p.click('.actions a[href="#silicon"]');
    const total=async()=>await p.locator("#count").innerText();
    assert.match(await total(),/12,000/);
    const sums=[];
    for(const index of [1,2]) {
      await p.locator("#tubes button").nth(index).click();
      const sizes=[];
      for(const i of [1,2,3,4]) {
        await p.locator("#clusters button").nth(i).click();
        sizes.push(Number((await total()).replaceAll(",","").match(/· (\d+) \/ 6000/)[1]));
      }
      assert.equal(sizes.reduce((a,b)=>a+b),6000);
      sums.push(sizes);
    }
    assert.notDeepEqual(...sums);
    await p.locator("#tubes button").first().click();
    await p.locator("#clusters button").first().click();
    for(const sel of ["#umap","#scatter"]) {
      const pt=await p.locator(sel).evaluate(canvas=>{
        return project(0,canvas.id==="umap"?0:2,canvas.clientWidth,canvas.clientHeight);
      });
      await p.locator(sel).click({position:{x:pt[0]+1,y:pt[1]+1}});
      assert.match(await total(),/^C[1-4]/);
      await p.locator("#clusters button").first().click();
    }
    await p.click("#timings summary");
    assert.equal(await p.locator("#timings").getAttribute("open"),"");
    await p.click('footer a[href="#brand"]');
    assert.equal(new URL(p.url()).hash,"#brand");
    const alternate = repo ? "" : "https://github.com/example/CytoRhytm";
    await p.addInitScript(value=>Object.defineProperty(window,"CYTO_REPO",{get:()=>value,set:()=>{}}),alternate);
    await p.reload();
    await checkLinks(alternate);
    assert.deepEqual(errors,[]);
    console.log("Navigation, one-step drag, six slides, zoom, keyboard, two linked plots and cluster totals passed",sums);
  } catch (error) { console.error(error); throw error; } finally {
    await browser.close();
  }
}
test().catch(err=>{console.error(err);process.exitCode=1});
