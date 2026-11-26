/* 离线评审入口。通过画板目录可载入独立样本，窗口内操作沿用本次的目标、安装方式和结果。 */
(()=>{
  const {entries,artboard,defaults}=SkillReviewScenarios;
  const get=id=>document.getElementById(id),stage=get("stage"),select=get("scene"),choices=get("choices");
  const indexed=new Map(entries.map((entry,index)=>[entry[0],index]));
  let page="library",state=defaults(page),timer,launchFocus=null;
  entries.forEach(([id,title],i)=>select.add(new Option("R"+String(i).padStart(2,"0")+" · "+title,id)));
  const announce=message=>get("announcer").textContent=message;
  function reset(id){clearTimeout(timer);page=id;state=defaults(id);show(id);}
  function show(id){
    if(!indexed.has(id))return;
    if(page!==id){clearTimeout(timer);state.running=false;state.detailHidden=false;}
    page=id;select.value=id;history.replaceState(null,"","#"+id);
    const i=indexed.get(id);get("previous").disabled=i===0;get("next").disabled=i===entries.length-1;
    get("description").textContent=entries[i][2];
    paint();
  }
  function paint(){
    const last=document.activeElement?.closest?.("[data-action]")?.getAttribute("data-action");
    const board=SkillWorkspaceBoards.visibility(artboard(page,state),state.detailHidden);
    stage.style.setProperty("--board-width",board.width+"px");
    stage.innerHTML=`<svg class="board" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${board.width} ${board.height}" role="group" aria-label="${SkillUI.esc(entries[indexed.get(page)][1])}">${SkillUI.svg(board)}</svg>`;
    const root=stage.querySelector("svg>g");
    if(board.children.some(el=>el.name==="父窗口遮罩")){
      const sheet=root.lastElementChild;sheet.setAttribute("role","dialog");sheet.setAttribute("aria-modal","true");
      for(const peer of root.children)if(peer!==sheet){peer.setAttribute("aria-hidden","true");peer.querySelectorAll("[tabindex]").forEach(n=>n.setAttribute("tabindex","-1"));}
    }
    if(last){const same=[...stage.querySelectorAll("[data-action]")].find(n=>n.getAttribute("data-action")===last&&n.getAttribute("tabindex")==="0");same?.focus({preventScroll:true});}
  }
  function pop(title,rows,para=""){
    launchFocus=document.activeElement;get("dialogTitle").textContent=title;
    const body=get("dialogBody");body.replaceChildren();
    if(para){const text=document.createElement("p");text.textContent=para;body.append(text);}
    rows.forEach(([label,callback])=>{const b=document.createElement("button");b.type="button";b.textContent=label;b.onclick=()=>{choices.close();callback();};body.append(b);});
    if(!choices.open)choices.showModal();
    return body;
  }
  function search(market){
    const source=market?Object.entries(SkillMarketBoards.products).map(([name,item])=>[name,item.sub]):SkillWorkspaceBoards.basicList.map(([key,detail])=>[key,detail]);
    const body=pop(market?"搜索商城":"搜索本机 Skill",[]),input=document.createElement("input"),list=document.createElement("div");
    input.type="search";input.setAttribute("aria-label","搜索词");input.value=market?"":state.query||"";
    body.append(input,list);list.style.display="grid";list.style.gap="5px";
    function refresh(){
      const needle=input.value.toLowerCase();list.replaceChildren();
      const matches=source.filter(item=>item.join(" ").toLowerCase().includes(needle));
      matches.forEach(([name,detail])=>{const b=document.createElement("button");b.type="button";b.textContent=name+" · "+detail;
        b.onclick=()=>{choices.close();if(market){state.product=name;show("product");}else{state.query=input.value;openSkill(name);}};list.append(b);});
      if(!matches.length)list.textContent="没有匹配的 Skill";
    }
    input.oninput=refresh;input.onkeydown=event=>{if(event.key==="Enter"){event.preventDefault();if(market){list.querySelector("button")?.click();return;}state.query=input.value;choices.close();show("library");}};refresh();input.focus();
  }
  function openSkill(name){
    state.focus=name;
    const destinations={tdd:"library","grill-me":"sources","api-contract":"version","commit-guide":"managed","a11y-check":"evaluation","design-review":"repair","doc-lens":"overview","release-notes":"rollback"};
    show(destinations[name]||"library");
  }
  function install(name,explicit){
    state.product=name;state.conflictResult=false;
    if(!explicit&&state.hasDefaults){
      if(state.saved){state.targets=[...state.saved.targets];state.mode=state.saved.mode;}
      if(name==="patch-review"&&state.targets[2]){show("conflict");return;}
      show("installed");return;
    }
    if(state.saved){state.targets=[...state.saved.targets];state.mode=state.saved.mode;}
    show("setup");
  }
  function download(){
    const data={skill:"commit-guide",sample:true,check:state.check==="quick"?"file-list":"static",status:state.check==="quick"?"findings":state.ranStatic?"completed":"incomplete"};
    const url=URL.createObjectURL(new Blob([JSON.stringify(data,null,2)],{type:"application/json"}));
    const a=document.createElement("a");a.href=url;a.download="starcat-skill-demo-report.json";a.click();setTimeout(()=>URL.revokeObjectURL(url),500);
  }
  function route(action){
    const [cmd,arg]=action.split(":");
    if(cmd==="go"){
      if(["agent","codex","cursor"].includes(arg)){state.agent={agent:"Claude Code",codex:"Codex",cursor:"Cursor"}[arg];state.agentTab=1;state.assignFocus=null;show("agent");return;}
      if(["material","uninstall","remove","import"].includes(arg)){state.done=null;if(page==="managed"&&state.materialized===undefined)state.materialized=false;}
      if(arg==="batch")state.retried=false;
      if(arg==="market"){state.conflictResult=false;state.product="patch-review";}
      if(arg==="product"&&page==="market")state.product="patch-review";
      if(arg==="managed"&&!["material","uninstall","remove","paused","evaluation"].includes(page)){state.focus="commit-guide";state.single=false;}
      if(arg==="library")state.focus="tdd";
      show(arg);return;
    }
    if(cmd==="tab"){
      const [name,dest]=arg.split(",");state.focus=name;
      if(page==="compact"&&dest==="locations"){state.detailHidden=false;paint();return;}
      if(dest==="locations"){if(name==="tdd"||name==="grill-me")show(name==="tdd"?"library":"sources");else show("managed");}
      else if(dest==="version"&&name!=="api-contract")show("rollback");
      else show(dest);
      return;
    }
    if(cmd==="agent"){state.agentTab=["covered","available","issues"].indexOf(arg);paint();return;}
    if(cmd==="cell"){[state.cellSkill,state.cellTarget]=arg.split(",").map(Number);paint();return;}
    if(cmd==="mode"){state.mode=arg;paint();return;}
    if(cmd==="source"){state.source=Number(arg);paint();return;}
    if(cmd==="file"){state.file=arg;paint();return;}
    if(cmd==="target"){state.targets[Number(arg)]=!state.targets[Number(arg)];paint();return;}
    if(cmd==="remember"){state.remember=!state.remember;paint();return;}
    if(cmd==="product"){state.product=arg;show("product");return;}
    if(["options","install","quickInstall"].includes(cmd)){install(arg,cmd==="options");return;}
    if(cmd==="confirmStore"){
      if(!state.targets.some(Boolean))return;
      if(state.remember){state.hasDefaults=true;state.saved={targets:[...state.targets],mode:state.mode};}
      if(state.targets[2]&&state.product==="patch-review"){show("conflict");return;}
      show("installed");return;
    }
    if(cmd==="anotherProduct"){state.product="trace-notes";show(state.hasDefaults?"quick":"product");return;}
    if(cmd==="confirmConflict"||cmd==="repoLocations"){state.product="patch-review";state.conflictResult=true;show("installed");return;}
    if(cmd==="closeRepo"||cmd==="openRepo"){state.repoClosed=cmd==="closeRepo";paint();return;}
    if(cmd==="assignImported"){state.assignFocus="grill-me";state.agentTab=1;show("agent");return;}
    if(cmd==="singleInstall"){state.single=true;state.focus=state.assignFocus||"commit-guide";state.note=state.mode==="copy"?"已回读 1 份独立副本。":"已回读 1 个受管链接。";show("managed");return;}
    if(cmd==="stopBatch"){clearTimeout(timer);state.running=false;show("retry");return;}
    if(cmd==="repair"){state.repairKind=arg;state.repaired=false;paint();return;}
    if(cmd==="openAccess"){state.repairKind="access";show("repair");return;}
    if(cmd==="check"){state.check=arg;paint();return;}
    if(cmd==="exportReport"){download();return;}
    if(cmd==="toolPicker"){pop("选择本地扫描器",[["使用演示扫描器",()=>{state.scanner=true;paint();}]],"本原型使用固定样本演示工具配置。");return;}
    if(cmd==="runCheck"){if(state.check!=="quick"&&state.scanner)state.ranStatic=true;pop("重新检查",[[ "查看报告",()=>paint()]],state.check==="quick"?"快速检查已完成，发现 1 项。":state.ranStatic?"演示扫描已完成，可以导出结果。":"缺少本地扫描器，本次检查未完整完成。");return;}
    if(cmd==="filters"){pop("筛选本机资料库",["所有来源","Magpie","CC Switch","Starcat"].map(option=>[option,()=>{state.filter=option;show(option==="CC Switch"?"sources":"library");}]));return;}
    if(cmd==="clearFilter"){state.query="";state.filter="所有来源";show("library");return;}
    if(cmd==="searchMarket"||cmd==="searchLibrary"){search(cmd==="searchMarket");return;}
    if(cmd==="compactNav"){pop("工作范围",[["全部 Skill",()=>show("compact")],["需要处理",()=>show("repair")],["Skill 商城",()=>show("market")]]);return;}
    if(cmd==="compactDetail"){state.detailHidden=!state.detailHidden;paint();return;}
    if(cmd==="moreManaged"){pop("更多操作",[["从 Starcat 资料库移除…",()=>route("go:remove")]]);return;}
    if(cmd==="do"){
      if(arg==="batch"){state.running=true;paint();timer=setTimeout(()=>{state.running=false;show("result");},3600);return;}
      if(arg==="retry"){state.retried=true;show("result");return;}
      if(arg==="repo"){state.repoDone=true;paint();return;}
      if(arg==="pause"||arg==="resume"){state.paused=arg==="pause";state.note=null;show("paused");return;}
      if(arg==="body"){if(!state.single)state.focus="commit-guide";show("managed");return;}
      if(arg==="repair"){state.repaired=true;paint();return;}
      if(["import","material","uninstall","remove"].includes(arg)){state.done=arg;if(arg==="import")state.imported=true;if(arg==="material")state.materialized=true;if(arg==="uninstall")state.uninstalled=true;paint();return;}
      if(arg==="update"||arg==="rollback"){state.updated=arg==="update";state.rolledBack=arg==="rollback";state.rollbackReview=false;paint();return;}
      if(arg==="showRollback"||arg==="cancelRollback"){state.rollbackReview=arg==="showRollback";paint();return;}
    }
  }
  function act(event){
    const el=event.target.closest("[data-action]");
    if(!el||el.closest('[aria-hidden="true"]'))return;
    event.preventDefault();route(el.dataset.action);
  }
  stage.addEventListener("click",act);
  stage.addEventListener("keydown",event=>{if(["Enter"," "].includes(event.key))act(event);});
  choices.addEventListener("close",()=>{if(launchFocus?.isConnected)launchFocus.focus({preventScroll:true});});
  document.addEventListener("keydown",event=>{
    if(choices.open)return;
    if((event.metaKey||event.ctrlKey)&&event.key.toLowerCase()==="f"){
      if(["overview","files"].includes(page)&&document.activeElement?.closest('[data-layer="内容与操作"]'))return;
      event.preventDefault();search(["market","product","quick"].includes(page));return;
    }
    const sheet=stage.querySelector('[role="dialog"]');
    if(sheet&&event.key==="Escape"){const close=sheet.querySelector('[aria-label="关闭"]');if(close){event.preventDefault();route(close.dataset.action);}}
    if(sheet&&event.key==="Tab"){
      const els=[...sheet.querySelectorAll('[tabindex="0"]')],last=els.length-1;
      if(!els.includes(document.activeElement)||(event.shiftKey&&document.activeElement===els[0])||(!event.shiftKey&&document.activeElement===els[last])){
        event.preventDefault();els[event.shiftKey?last:0]?.focus();
      }
    }
  });
  select.onchange=()=>reset(select.value);
  get("previous").onclick=()=>reset(entries[indexed.get(page)-1][0]);
  get("next").onclick=()=>reset(entries[indexed.get(page)+1][0]);
  get("reset").onclick=()=>{reset(page);announce("已重置当前示例");};
  get("zoom").onclick=()=>{const actual=stage.classList.toggle("actual");get("zoom").textContent=actual?"适合窗口":"实际大小";};
  window.addEventListener("hashchange",()=>{const id=decodeURIComponent(location.hash.slice(1));if(indexed.has(id))reset(id);});
  const initial=decodeURIComponent(location.hash.slice(1));reset(indexed.has(initial)?initial:"library");
})();
