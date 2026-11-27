/* 批量预检、逐项回读和维护操作共用固定操作栏；每个结果携带确切的 Skill、目录与归属。 */
const SkillOperationBoards = (() => {
  const u=typeof require==="function"?require("./界面.js"):SkillUI;
  const work=typeof require==="function"?require("./工作台.js"):SkillWorkspaceBoards;
  const market=typeof require==="function"?require("./商城.js"):SkillMarketBoards;
  const {frame,rect,text,icon,button,mark,pill,rule,section,notice,check,segments,targets,byId}=u;
  const {shell,title,skillHead,locationRows,sourceBox,footer}=work;
  const items=["commit-guide","a11y-check"];
  const batchRows=[["commit-guide","Starcat 受管",""],["a11y-check","Starcat 受管",""]];
  function matrix(state={}) {
    const {root,c,p}=shell("matrix",{wide:true,bar:"分配对照",back:"library",trail:"2 个 Skill · 3 个目录"});
    const si=state.cellSkill??1,ti=state.cellTarget??2,skill=items[si],target=targets[ti];
    title(p,c,"分配对照","所选 Skill 来自 Starcat 资料库。每一列对应一个实际目录。",34,88);
    const split=817,table=frame(p,"Skill 与物理目录",32,219,752,265);
    text(table,"Skill",12,0,190,37,14,600,c.sub);
    targets.forEach((t,i)=>{text(table,t.name,205+i*179,0,174,36,15,650,c.ink,"center");});
    rule(table,c,0,48,752);
    items.forEach((id,row)=>{
      const y=60+row*81,item=byId(id);
      mark(table,c,item[2],10,y+12,33,item[3]);text(table,id,55,y+2,145,30,15,650,c.ink);
      text(table,"Starcat 本体",55,y+35,141,20,12,450,c.sub);
      targets.forEach((t,col)=>{
        const on=si===row&&ti===col,empty=col!==2,ok=!empty&&row===0,fg=empty?c.sub:ok?c.good:c.warn;
        const box=frame(table,id+" · "+t.name,209+col*179,y,166,65,null,"cell:"+row+","+col);
        rect(box,"状态格",0,0,166,65,on?c.selected:empty?c.tint:ok?c.mint:c.sand,8,on?c.blue:null);
        icon(box,empty?"plus":ok?"check":"attention",19,23,17,fg);
        text(box,empty?"待分配":ok?"已覆盖":"同名冲突",47,12,107,41,14,600,fg);
      });
    });
    rule(p,c,32,470,752);section(p,c,"目标目录",34,502,752);
    locationRows(p,c,550,targets.map(t=>[t.key,t.name,t.path+"  ·  "+t.also,""]),{x:34,width:746,rowH:66});
    rect(p,"单元格详情分隔",split,194,1,567,c.line);
    const sx=split+26,sw=p.width-sx-29;
    section(p,c,"所选单元格",sx,214,sw);
    text(p,skill,sx,257,sw,40,24,650,c.ink);
    text(p,target.name,sx,306,sw,25,15,600,c.ink);
    text(p,target.path+"/"+skill,sx,342,sw,26,13,450,c.sub,"left",true);
    rule(p,c,sx,393,sw);
    const occupied=ti===2;
    pill(p,c,occupied?(si?"同名冲突":"同内容 · 已覆盖"):"目标空闲",sx,425,occupied&&!si?132:91,occupied?(si?"warn":"good"):"blue");
    const lines=occupied?(si?["当前是外部实体，文件内容有差异。","执行分配将跳过这个目标，保留原文件。"]:["当前是外部实体，完整内容相同。","覆盖状态计入该 Agent，保留原管理权。"]):["可以在此创建链接，指向 Starcat 本体。",target.also+"。"];
    lines.forEach((s,i)=>text(p,s,sx,471+i*32,sw,26,14,450,c.ink));
    footer(p,c,"返回列表将保留搜索条件、已选条目和滚动位置。",[["返回列表","go:library",100],["预览 6 项分配","go:batch",145,"primary"]]);
    return root;
  }
  function batch(id,state={}) {
    const preview=id==="batch",retry=id==="retry",retried=!!state.retried;
    const {root,p,c}=shell(id,{bar:preview?"分配预览":retry?"重新预检":"操作结果",batch:true,rows:batchRows,selected:"none",footer:"2 个受管 Skill",trail:"Claude Code、Codex、Cursor"});
    if(preview&&state.running){
      title(p,c,"正在创建链接","Claude Code 的两个链接已建立。Codex 的两个入口尚未写入。",30,88);
      notice(p,c,30,193,p.width-60,"已创建 2 / 4 个链接","Cursor 的两项目标已完成预检，其中一项同内容，另一项有冲突。","blue");
      locationRows(p,c,328,items.map(name=>["link","待写入 · Codex","~/.agents/skills/"+name,"未执行","neutral"]),{rowH:74});
      footer(p,c,"停止时保留已经写入的入口。",[["停止后续写入","stopBatch",146]]);
      return root;
    }
    const outcome=preview?"将创建 4 个链接":retry?"2 项尚未执行":retried?"重试已创建 2 个链接":"已创建 4 个链接";
    title(p,c,outcome,preview?"2 个 Skill × 3 个物理目录。确认后才写入。":retry?"取消后保留已完成的结果。只重试 Codex 的两个目标。":retried?"历史结果已保留。两个 Codex 入口已重新读取。":"6 项均已核对，Cursor 的两份外部文件保留原状。",30,89);
    const textStats=retry?["2 项待重试","2 项此前创建","2 项跳过"]:["4 个"+(preview?"待创建":"已创建"),"1 个同内容","1 个同名冲突"];
    textStats.forEach((label,i)=>pill(p,c,label,30+i*125,183,112,["blue","good","warn"][i]));
    rule(p,c,30,240,p.width-60);
    if(retry){
      section(p,c,"本次重试",30,264,p.width-60,"2 个目标");
      locationRows(p,c,312,items.map(name=>["link",name+"  →  Codex","~/.agents/skills/"+name,"待创建","blue"]),{rowH:70});
      section(p,c,"上次结果",30,490,p.width-60,"4 项");
      text(p,"Claude Code 已创建 2 个链接。",32,541,p.width-66,25,15,550,c.ink);
      text(p,"Cursor 有 1 项同内容、1 项冲突，两份外部文件均保留。",32,581,p.width-66,25,15,450,c.sub);
      footer(p,c,"重新核对这两个目标后执行",[["查看对照","go:matrix",104],["重试 2 项","do:retry",122,"primary"]]);return root;
    }
    items.forEach((name,si)=>{
      const y=260+si*239;
      section(p,c,name,30,y,p.width-60,"Starcat 本体");
      locationRows(p,c,y+39,targets.map((t,i)=>{
        const filled=i===2,conflict=filled&&si===1;
        const label=filled?(conflict?"跳过 · 冲突":"已覆盖"):preview?"将创建":(retried&&i===1?"重试成功":"已创建");
        return [filled?(conflict?"attention":"check"):"link",t.name,t.path+"/"+name+"  ·  "+(filled?(conflict?"外部实体内容不同":"外部实体内容相同"):t.also),label,conflict?"warn":filled||!preview?"good":"blue"];
      }),{rowH:59});
    });
    footer(p,c,preview?"新链接统一指向 Starcat 本体。":"已核对每个受管入口及外部文件。",preview?[["返回对照","go:matrix",99],["创建 4 个链接","do:batch",146,"primary"]]:[["查看使用位置","go:managed",133],["返回对照","go:matrix",102]]);
    return root;
  }
  function repair(state={}) {
    const mode=state.repairKind||"body",done=!!state.repaired;
    const rows=[["design-review","受管本体缺失 · 2 个入口断开",""],["doc-lens","上次发现的位置已消失",""],["release-notes","扫描未完整完成",""]];
    const {root,p,c}=shell("repair",{current:"repair",heading:"需要处理",rows,selected:mode==="missing"?"doc-lens":mode==="access"?"release-notes":"design-review",bar:"诊断与修复",trail:"本机扫描",footer:"3 个 Skill · 9 个目录待重新读取"});
    const doneTitle={body:"共享本体已恢复",entry:"已重建所选入口",missing:"已忘记失效记录",access:"已重新检测目录"}[mode];
    title(p,c,done?doneTitle:"需要处理",done?"本次操作结果保留在这里。":"先确认问题出在本体、单个入口，还是扫描目录。",30,89);
    segments(p,c,["本体缺失","单个断链","已失效","暂不可读"],["body","entry","missing","access"].indexOf(mode),30,187,463,["repair:body","repair:entry","repair:missing","repair:access"]);
    const cfg={
      body:["受管本体缺失","存在可核验的本地主副本，可按原回执恢复。","恢复共享本体","两个已有链接会同时恢复读取。"],
      entry:["一个受管入口失效","受管本体可读，原目录没有被其他文件占用。","重建 1 个入口","仅重建 Claude Code 的原链接。"],
      missing:["发现记录已失效","之前找到的 doc-lens 已不在记录的位置。","忘记此记录","移除发现记录，保留磁盘上的其他内容。"],
      access:["9 个目录暂不可读","扫描未覆盖这些目录，其中的条目保持上次状态。","重新检测","恢复目录访问权限后可重新检测。"]
    }[mode];
    const results={body:"两个路径都再次指向同一份 Starcat 本体。",entry:"Claude Code 的链接已重新指向原本体。",missing:"已清除该位置的发现记录。",access:"已恢复读取 8 个目录，仍有 1 个目录需要授权。"};
    notice(p,c,30,254,p.width-60,done?doneTitle:cfg[0],done?results[mode]:cfg[1],done&&mode!=="access"?"good":"warn");
    section(p,c,mode==="access"?"扫描目录":"本次影响",30,355,p.width-60);
    const affected=mode==="body"?[["box","design-review · Starcat 本体","恢复以前校验过的完整内容","恢复本体","blue"],["link","Claude Code","~/.claude/skills/design-review","原链接","neutral"],["link","Codex","~/.agents/skills/design-review","原链接","neutral"]]:mode==="entry"?[["link","Claude Code","~/.claude/skills/design-review","重建链接","blue"]]:mode==="missing"?[["folder","doc-lens","~/.cursor/skills/doc-lens  ·  上次检测已消失","失效记录","warn"]]:[["folder","本机自选目录","授权后可重新扫描，保留上次的归属和发现时间。","访问受限","warn"]];
    locationRows(p,c,404,affected,{rowH:74});
    text(p,done?results[mode]:cfg[3],30,659,p.width-63,28,15,500,c.ink);
    footer(p,c,done?"操作结果保留到手动关闭。":"范围和归属已按物理路径整理。",[[done?"返回资料库":cfg[2],done?"go:library":"do:repair",145,done?"normal":"primary"]]);return root;
  }
  function paused(state={}) {
    const restored=state.paused===false,name=state.single?state.focus||"commit-guide":"commit-guide";
    const target=state.single?targets.find(t=>t.name===state.agent)||targets[0]:targets[0];
    const activeRows=restored?[work.basicList[0],[name,"Starcat 链接 · 当前可读",""]]:[work.basicList[0]];
    const {root,p,c}=shell("paused",{current:target.key==="claude"?"agent":target.key,heading:target.name,agent:true,agentTab:0,selected:restored?name:"none",rows:activeRows,footer:activeRows.length+" 个当前可用条目",bar:"最近操作",trail:target.name});
    title(p,c,(restored?"已恢复给 ":"已暂停给 ")+target.name+" 使用",name+" · Starcat 受管",30,91);
    notice(p,c,30,192,p.width-60,restored?"原目录已重新建立链接":"当前条目已移出「已覆盖」",restored?"使用此目录的 Agent 可从原路径再次读取。":"操作卡保留在这里，可以立即恢复。",restored?"good":"blue");
    section(p,c,"使用位置",30,300,p.width-60);
    locationRows(p,c,348,[[ "link",target.name+" · "+target.also,target.path+"/"+name,restored?"使用中":"已暂停",restored?"good":"warn"],...state.single?[]:[["link","共享目录 · Codex 等","~/.agents/skills/commit-guide","使用中","good"]]],{rowH:78});
    section(p,c,"本体",30,553,p.width-60);sourceBox(p,c,593,"Starcat 资料库","Skills / "+name,"Starcat 受管","box","blue");
    footer(p,c,"从「全部 Skill → 使用位置」也可找回此操作。",[[restored?"暂停此入口":"查看本体","do:"+(restored?"pause":"body"),115],[restored?"返回 "+target.name:"恢复此入口",restored?"go:"+(target.key==="claude"?"agent":target.key):"do:resume",130,"primary"]]);return root;
  }
  const plans={
    material:{name:"commit-guide",head:"转为实体副本",sub:"只转换 Claude Code 所在的入口",row:[
      ["swap","将替换的链接","~/.claude/skills/commit-guide  ·  OpenCode 也读取这里","转为实体","blue"],
      ["link","仍跟随本体的链接","~/.agents/skills/commit-guide  ·  Codex 等共用","保留链接","neutral"],
      ["box","Starcat 资料库本体","Skills / commit-guide","保留本体","neutral"]],
      note:"转换后，Claude Code 可以独立修改文件。",detail:"先校验完整副本，再替换该链接。失败时恢复原链接。",action:"转换 1 个入口",kind:"primary",done:"Claude Code 的链接已转为实体副本"},
    uninstall:{name:"commit-guide",head:"从所选目录卸载",sub:"commit-guide 只剩 1 个受管软链接",row:[
      ["unlink","将解除的最后一个链接","~/.agents/skills/commit-guide  ·  Codex、Cline、OpenCode、Pi 共读","解除链接","warn"],
      ["copy","Claude Code 的独立副本","~/.claude/skills/commit-guide","保留副本","neutral"],
      ["box","Starcat 资料库本体","Skills / commit-guide","保留本体","neutral"]],
      note:"共读这个目录的 Agent 将同时失去这一入口。",detail:"以后仍可从资料库重新创建链接。",action:"卸载 1 个入口",kind:"danger",done:"已解除所选目录的最后一个链接"},
    remove:{name:"commit-guide",head:"从 Starcat 资料库移除",sub:"commit-guide · 将本体移入废纸篓前核对影响范围",row:[
      ["unlink","解除 1 个受管链接","~/.agents/skills/commit-guide  ·  共享这个目录的 Agent 将失去入口","解除链接","warn"],
      ["copy","保留 1 个独立副本","~/.claude/skills/commit-guide  ·  独立文件继续可读","保留副本","neutral"],
      ["trash","移入废纸篓的本体","Starcat 资料库 / commit-guide  →  废纸篓 / commit-guide","移入废纸篓","warn"]],
      note:"外部原件和独立副本继续可用。",detail:"操作结束后，可在 Finder 中定位以 Skill 名命名的本体。",action:"移入废纸篓",kind:"danger",done:"受管本体已移入废纸篓"},
    import:{name:"grill-me",head:"将外部 Skill 加入资料库",sub:"grill-me · 两份来源的完整文件内容相同",row:[],
      note:"选择一个来源，复制到 Starcat 资料库。",detail:"两个外部原件保留原管理方，之后的分配统一使用受管本体。",action:"加入资料库",kind:"primary",done:"grill-me 已加入 Starcat 资料库"}
  };
  function plan(id,state={}) {
    const source=id==="import",details=typeof require==="function"?require("./详情.js"):SkillInspectBoards;
    const cfg={...plans[id]},name=source?"grill-me":state.focus||"commit-guide";
    if(state.single&&!source){
      const target=targets.find(t=>t.name===state.agent)||targets[0],copy=state.materialized||state.mode==="copy",path=target.path+"/"+name;
      cfg.sub=name+" · "+target.name+" · "+target.also;
      const base=["box","Starcat 资料库本体","Skills / "+name,"保留本体","neutral"];
      if(id==="material"){
        cfg.row=[["swap","将替换的链接",path,"转为实体","blue"],base];cfg.note=target.name+" 将获得一份独立副本。";cfg.done=target.name+" 的链接已转为实体副本";
      }else if(id==="uninstall"){
        cfg.row=[[copy?"copy":"unlink",copy?"卸载所选受管副本":"解除最后一个受管链接",path,copy?"卸载副本":"解除链接","warn"],base];
        cfg.note="将重新核对目标归属和文件内容。";cfg.done="已从 "+target.name+" 卸载所选入口";
      }else{
        const entry=copy?["copy","保留独立副本",path,"保留副本","neutral"]:["unlink","解除受管链接",path,"解除链接","warn"];
        cfg.row=[...state.uninstalled?[]:[entry],["trash","移入废纸篓的本体","Starcat 资料库 / "+name+" → 废纸篓 / "+name,"移入废纸篓","warn"]];
      }
    }
    const root=source?work.library("sources"):details.managed({...state,materialized:id!=="material"&&state.materialized!==false}),c=u.light;root.name=id;
    const cancel=source?"go:sources":"go:managed";
    const twoLinks=!source&&!state.single&&id!=="material"&&state.materialized===false;
    const b=market.sheet(root,c,cfg.head,twoLinks?"commit-guide · 核对当前受管链接与本体":cfg.sub,816,637,cancel);
    const done=state.done===id;
    section(b,c,source?"选择本体来源":"文件与目录",30,135,756,source?"每份都包含完整内容":"按物理路径列出");
    if(source){
      [[ "CC Switch","~/.cc-switch/skills/grill-me"],["Magpie","~/.config/magpie/library/skills/grill-me"]].forEach(([owner,path],i)=>{
        const checked=(state.source??1)===i, row=frame(b,owner,30,184+i*82,755,74,null,"source:"+i);
        rect(row,"来源底色",0,0,755,74,checked?c.selected:c.tint,7,checked?c.rim:null);check(row,c,10,25,checked,"source:"+i,true,owner);
        text(row,owner,50,8,540,28,16,650,c.ink);text(row,path,50,40,598,22,13,450,c.sub,"left",true);
        pill(row,c,"外部管理",653,14,82,"neutral");
      });
      section(b,c,"入库后",30,376,756);text(b,"来源记录保留所选目录，Agent 分配使用新建的 Starcat 本体。",30,417,755,32,15,500,c.ink);
    }else{
      const rows=cfg.row.map(row=>[...row]);
      if(twoLinks){
        rows[0][1]=id==="remove"?"解除共享目录的受管链接":"将解除的受管链接";
        rows[1]=["link","Claude Code 的受管链接","~/.claude/skills/commit-guide",id==="remove"?"解除链接":"保留链接",id==="remove"?"warn":"neutral"];
      }
      locationRows(b,c,185,rows,{rowH:88});
    }
    notice(b,c,30,477,756,done?cfg.done:cfg.note,done?(id==="remove"?"废纸篓项目名为 "+name+"，已核对本次列出的入口。":"已回读受影响的入口和库记录。"):cfg.detail,done?"good":cfg.kind==="danger"?"warn":"blue");
    if(done)footer(b,c,"本次操作已完成",[[source?"继续分配给 Agent":id==="material"?"查看使用位置":"返回资料库",source?"assignImported":id==="material"?"go:managed":"go:library",161,"primary"]]);
    else footer(b,c,source?"新增 1 份受管本体":"确认前保留当前文件状态",[["取消",cancel,74],[cfg.action,"do:"+id,147,cfg.kind]]);
    return root;
  }
  return {matrix,batch,repair,paused,plan};
})();
if(typeof module!=="undefined")module.exports=SkillOperationBoards;
