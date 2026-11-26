/* Direct 工作台的窗口、分栏与本体视图。画板和离线走查共用这些对象，磁盘路径仅作显示。 */
const SkillWorkspaceBoards = (() => {
  const ui = typeof require === "function" ? require("./界面.js") : SkillUI;
  const {frame,rect,oval,text,icon,button,tool,pill,mark,rule,check,segments,section,notice,byId,catalog,targets}=ui;
  const railWidth=210, listWidth=364, top=60;
  const listConfigs=new WeakMap();
  const routes={tdd:"library","grill-me":"sources","api-contract":"version","commit-guide":"managed","a11y-check":"evaluation","design-review":"repair","doc-lens":"files","release-notes":"rollback","patch-review":"installed","trace-notes":"installed"};
  const basicList=[
    ["tdd","Magpie · 4 个链接","另有同名内容"],["grill-me","CC Switch、Magpie","2 份相同本体"],
    ["api-contract","Starcat 资料库","可更新"],["commit-guide","Starcat 资料库",""],
    ["a11y-check","Starcat 资料库",""],["design-review","Starcat 资料库","链接异常"],
    ["doc-lens","Starcat 资料库",""],["release-notes","Starcat 资料库",""]
  ];
  function title(parent,c,name,caption,x=30,y=22,w=700) {
    text(parent,name,x,y,w,42,30,650,c.ink);
    if(caption)text(parent,caption,x,y+49,w,24,14,450,c.sub);
  }
  function navRow(side,c,key,label,target,y,current,count) {
    const active=current===target, row=frame(side,label,11,y,188,36,null,"go:"+target);
    if(active)rect(row,"选中工作范围",0,0,188,36,c.selected,8);
    icon(row,key,12,9,18,active?c.blue:c.sub);
    text(row,label,41,0,115,36,14,active?650:500,active?c.blue:c.ink);
    if(count)text(row,count,150,0,26,36,12,550,active?c.blue:c.sub,"right");
  }
  function navigation(root,c,H,current) {
    const side=frame(root,"工作范围",0,0,railWidth,H,c.rail);
    ["#FA625B","#F8BD4F","#36C74E"].forEach((color,i)=>oval(side,"窗口控制",18+20*i,24,12,12,color));
    icon(side,"sidebar",170,21,18,c.sub);
    text(side,"Skill 管理",21,82,165,34,23,650,c.ink);
    const groups=[
      ["资料库",151,[["library","全部 Skill","library"],["attention","需要处理","repair","3"],["update","可更新","version","1"]]],
      ["Agent",332,[["claude","Claude Code","agent"],["codex","Codex","codex"],["cursor","Cursor","cursor"]]],
      ["发现",510,[["store","Skill 商城","market"]]]
    ];
    for(const [heading,y,rows] of groups){
      text(side,heading,23,y,160,22,12,650,c.sub);
      rows.forEach(([key,label,target,count],i)=>navRow(side,c,key,label,target,y+28+i*39,current,count));
    }
    rule(side,c,17,H-71,175);const scan=frame(side,"本机扫描",15,H-59,178,54,null,"go:scan");
    icon(scan,"scan",7,10,17,c.sub);text(scan,"本机扫描",33,3,124,22,13,550,c.ink);
    text(scan,"9 个目录待重新读取",33,25,143,18,12,450,c.sub);
    rect(side,"侧栏分隔线",railWidth-1,0,1,H,c.line);
  }
  function listRows(p,c,rows,sel,start=157,height=74,selected=[],fromAgent=false) {
    rows.forEach(([id,desc,annotation],index)=>{
      const item=byId(id), chosen=sel===id||selected.includes(id);
      const row=frame(p,id,10,start+index*height,p.width-20,height-3,null,fromAgent&&id==="commit-guide"?"go:agent":"go:"+(routes[id]||"library"));
      if(chosen)rect(row,"选中行",0,0,row.width,row.height,c.selected,8);
      else if(index%2===1)rect(row,"交替列表行",0,0,row.width,row.height,c.tint,6);
      mark(row,c,item[2],11,Math.floor((row.height-38)/2),38,item[3]);
      text(row,id,62,10,row.width-78,24,16,620,c.ink);
      text(row,desc,62,37,row.width-76,21,12,450,c.sub);
      if(annotation){const aw=annotation.length*12+16;pill(row,c,annotation,row.width-aw-10,10,aw,annotation.includes("异常")?"warn":annotation==="可更新"?"blue":"neutral");}
      if(selected.includes(id))icon(row,"check",row.width-29,40,16,c.blue,2);
    });
  }
  function search(p,c,placeholder,x,y,w) {
    rect(p,"搜索栏",x,y,w,34,c.tint,8,c.line);icon(p,"search",x+10,y+9,16,c.sub);
    text(p,placeholder,x+34,y,w-84,34,13,450,c.sub);text(p,"⌘F",x+w-42,y,31,34,12,500,c.sub,"right");
  }
  function listPane(root,c,H,opts,left=railWidth,width=listWidth) {
    const p=frame(root,"Skill 列表",left,0,width,H,c.list);
    listConfigs.set(p,opts);
    rect(p,"工具栏",0,0,width,top,c.bar);
    if(opts.compact){
      ["#FA625B","#F8BD4F","#36C74E"].forEach((color,i)=>oval(p,"窗口控制",15+19*i,24,11,11,color));
      tool(p,c,"显示工作范围","sidebar",78,15,"compactNav");
      text(p,"全部 Skill",123,11,width-174,37,16,650,c.ink);
      if(opts.hidden)tool(p,c,"显示详情","inspector",width-42,15,"compactDetail");
      else tool(p,c,"分配对照","grid",width-42,15,"go:matrix");
    }else{
      text(p,opts.heading||"全部 Skill",19,9,width-112,41,19,650,c.ink);
      tool(p,c,"分配对照","grid",width-93,15,"go:matrix");tool(p,c,"导入 Skill","plus",width-47,15,"go:import");
      if(opts.hidden)tool(p,c,"显示详情","inspector",width-136,15,"compactDetail");
    }
    rule(p,c,0,top-1,width);const find=frame(p,"搜索 Skill",16,77,width-32,34,null,"searchLibrary");
    search(find,c,opts.query||"搜索 Skill",0,0,width-32);
    if(opts.agent){
      segments(p,c,["已覆盖","待分配","需处理"],opts.agentTab??1,16,124,width-32,["agent:covered","agent:available","agent:issues"]);
    } else {
      const active=opts.filter||"所有来源";
      button(p,c,active,16,123,active==="所有来源"?100:124, "filters","normal","sliders",28);
      if(opts.batch)text(p,"已选 2 项",width-124,122,106,29,13,650,c.blue,"right");
      else text(p,opts.hint||"按名称",width-129,122,111,29,12,500,c.sub,"right");
    }
    const rows=opts.rows||basicList;
    listRows(p,c,rows,opts.selected||"tdd",172,opts.rowH||73,opts.batch?["commit-guide","a11y-check"]:[],!!opts.agent);
    if(!rows.length){
      text(p,"没有匹配的 Skill",20,252,width-40,34,18,600,c.ink,"center");
      button(p,c,"清除筛选",(width-104)/2,310,104,"clearFilter");
    }
    rule(p,c,0,H-46,width);
    text(p,opts.footer||"8 项 · 同内容来源已合并",17,H-40,width-38,30,12,450,c.sub);
    rect(p,"列表分隔线",width-1,0,1,H,c.line);
    return p;
  }
  function bar(p,c,title,trail="",back=null,hasInspector=true) {
    rect(p,"工具栏",0,0,p.width,top,c.bar);
    const left=back?54:27;
    if(back)tool(p,c,"返回","back",14,15,"go:"+back);
    text(p,title,left,8,p.width-225,42,15,600,c.ink);
    if(trail)text(p,trail,p.width-280,10,220,38,12,500,c.sub,"right");
    if(hasInspector)tool(p,c,"隐藏详情","inspector",p.width-45,15,"compactDetail");
    rule(p,c,0,top-1,p.width);
  }
  function shell(id,opts={}) {
    const H=opts.h||860,W=opts.w||1440,c=opts.dark?ui.dark:ui.light;
    const root=frame(null,id,0,0,W,H,c.page);
    if(!opts.compact)navigation(root,c,H,opts.current||"library");
    const left=opts.compact?0:railWidth;
    if(!opts.wide)listPane(root,c,H,opts,left,opts.compact?274:listWidth);
    const start=left+(opts.wide?0:opts.compact?274:listWidth);
    const p=frame(root,"内容与操作",start,0,W-start,H,c.page);
    bar(p,c,opts.bar||"使用位置",opts.trail||"",opts.back,!opts.wide);
    return {root,p,c};
  }
  function skillHead(p,c,id,summary,tab,actions=[],y=89) {
    const data=byId(id);
    mark(p,c,data[2],30,y,60,data[3]);
    text(p,id,105,y-3,p.width-290,39,30,650,c.ink);text(p,summary,106,y+37,p.width-178,23,14,450,c.sub);
    if(actions.length)button(p,c,actions[0],p.width-(actions[2]||148)-30,y+9,actions[2]||148,actions[1],"normal");
    segments(p,c,["说明","文件","使用位置","版本"],tab,30,y+85,335,["overview","files","locations","version"].map(value=>"tab:"+id+","+value));
    rule(p,c,0,y+138,p.width);
  }
  function sourceBox(p,c,y,owner,path,summary,key="box",tone="teal") {
    const w=p.width-60, b=frame(p,owner,30,y,w,78);
    rect(b,"本体区域",0,0,w,78,c.tint,9,c.line);mark(b,c,key,15,18,40,tone);
    text(b,owner,70,9,w-184,26,16,650,c.ink);
    text(b,path,70,40,w-92,23,13,450,c.sub,"left",true);
    if(summary)pill(b,c,summary,w-100,12,86,summary.includes("受管")?"blue":"neutral");
  }
  function locationRows(p,c,y,rows,{x=30,width=p.width-60,rowH=58}={}) {
    rows.forEach(([glyph,name,detail,status,tone,action],idx)=>{
      const b=frame(p,name,x,y+rowH*idx,width,rowH,null,action);
      icon(b,glyph,5,11,18,tone==="warn"?c.warn:c.sub);
      text(b,name,39,4,width-193,24,15,600,c.ink);
      text(b,detail,39,29,width-62,21,12,450,c.sub);
      if(status){const sw=Math.max(62,status.length*13+18);pill(b,c,status,width-sw-6,7,sw,tone||"neutral");}
      rule(b,c,0,rowH-1,width);
    });
  }
  function footer(p,c,detail,actions) {
    const y=p.height-68;
    rect(p,"固定操作栏",0,y,p.width,68,c.bar);rule(p,c,0,y,p.width);
    const total=actions.reduce((sum,a)=>sum+a[2]+9,0);
    if(detail)text(p,detail,27,y+17,p.width-total-62,32,12,450,c.sub);
    let x=p.width-total-20;
    actions.forEach(([label,action,width,kind])=>{button(p,c,label,x,y+17,width,action,kind||"normal");x+=width+9;});
  }
  /** 外部目录聚合时保留每个实体的来源与所有权；共享目录在入口列表中只出现一次。 */
  function library(id,state={}) {
    const compact=id==="compact", source=id==="sources", file=id==="files";
    const focus=source?"grill-me":(file?state.focus||"tdd":"tdd");
    const filter=state.filter||"所有来源",query=state.query||"";
    const matching=basicList.filter(([key,desc])=>(filter==="所有来源"||desc.includes(filter))&&(!query||[key,desc,byId(key)[1]].join(" ").toLowerCase().includes(query.toLowerCase())));
    const {root,p,c}=shell(id,{w:compact?1040:1440,h:compact?700:860,dark:compact,compact,selected:focus,bar:file?"文件阅读":"使用位置",trail:source?"2 份本体":"外部发现",rows:compact?matching.slice(0,6):matching,rowH:compact?68:73,filter,query,footer:matching.length+" 项 · 同内容来源已合并"});
    skillHead(p,c,focus,source?"设计前的追问 · 两份本体的完整内容一致":file?byId(focus)[1]:"测试驱动开发 · Magpie 本体",file?1:2,["加入 Starcat…","go:import",132],compact?77:89);
    if(file){
      const x=30,y=258;
      const files=focus==="tdd"?["SKILL.md","mocking.md","tests.md","agents/openai.yaml"]:["SKILL.md"];
      const current=files.includes(state.file)?state.file:files[0];
      section(p,c,"文件",x,y,196,files.length+" 项");section(p,c,current,244,y,p.width-275,current.endsWith(".md")?"Markdown":"YAML");
      files.forEach((name,i)=>{
        const selected=name===current,b=frame(p,name,x,y+45+i*42,187,36,null,"file:"+name);
        if(selected)rect(b,"选中文档",0,0,187,36,c.selected,6);
        icon(b,"file",9,9,16,selected?c.blue:c.sub);text(b,name,35,0,144,36,13,550,selected?c.blue:c.ink);
      });
      rect(p,"文件树分隔线",231,258,1,452,c.line);
      const documents={
        "SKILL.md":focus==="tdd"?["测试驱动开发","从一个能描述预期行为的测试开始。","先看到它失败，再写刚好足以通过测试的实现。","在测试持续通过的前提下，整理命名、结构和重复逻辑。","一次只验证一个行为","用可观察的输入和输出表达预期。"]:[byId(focus)[1],"在本文件阅读此 Skill 的用途、输入与操作说明。"],
        "mocking.md":["何时使用替身","在系统边界替换外部依赖，使测试保持可重复。","优先验证可观察的行为。"],"tests.md":["设计测试","用一个用例描述一个结果，覆盖边界与失败条件。"],
        "agents/openai.yaml":["Agent 配置","interface:","  display_name: TDD"]
      };
      const lines=documents[current];text(p,lines[0],245,318,p.width-280,44,27,650,c.ink);
      lines.slice(1,4).forEach((s,i)=>text(p,s,245,380+i*40,p.width-278,29,16,450,c.ink));
      if(lines.length>4){rule(p,c,245,518,p.width-278);text(p,lines[4],245,550,p.width-282,32,20,650,c.ink);text(p,lines[5],245,597,p.width-283,30,16,450,c.ink);}
      footer(p,c,"正文 16 pt", [["返回使用位置","tab:"+focus+",locations",124]]);return root;
    }
    if(source){
      section(p,c,"本机找到 2 份相同内容",30,254,p.width-60,"完整文件已核对");
      sourceBox(p,c,303,"CC Switch","~/.cc-switch/skills/grill-me","外部管理","box","blue");
      sourceBox(p,c,397,"Magpie","~/.config/magpie/library/skills/grill-me","外部管理");
      section(p,c,"管理权",30,523,p.width-60);
      text(p,"两份目录可独立移动或删除。选择其中一份入库后，",30,568,p.width-60,30,16,450,c.ink);
      text(p,"Starcat 会保存自己的本体，并用它给其他 Agent 创建入口。",30,604,p.width-60,30,16,450,c.ink);
      footer(p,c,"已按内容合并为 1 个列表条目",[["选择入库来源…","go:import",141,"primary"]]);return root;
    }
    section(p,c,"本体",30,compact?232:251,p.width-60,"上游仓库未知");
    sourceBox(p,c,compact?263:289,"Magpie","~/.config/magpie/library/skills/tdd","外部管理");
    section(p,c,"使用同一本体的入口",30,compact?358:397,p.width-60,"4 个物理目录");
    const rows=[
      ["link","共享目录","~/.agents/skills/tdd  ·  Codex、Cline、OpenCode、Pi","外部链接"],
      ["link","Claude Code","~/.claude/skills/tdd  ·  OpenCode 也读取此目录","外部链接"],
      ["link","Cursor","~/.cursor/skills/tdd","外部链接"],
      ["link","GitHub Copilot","~/.copilot/skills/tdd","外部链接"]
    ];
    locationRows(p,c,compact?391:438,rows,{rowH:compact?49:57});
    if(compact){text(p,"另有 ZCode 同名实体 · 内容不同",30,597,p.width-60,24,13,550,c.warn);}
    else{
      section(p,c,"其他同名内容",30,691,p.width-60);
      locationRows(p,c,730,[["compare","ZCode 单独保存的 tdd","5 个文件 · 与 Magpie 的 4 文件本体内容不同","独立实体","warn"]],{rowH:52});
    }
    footer(p,c,"解除入口需核对所属管理方",[["查看文件","go:files",92]]);return root;
  }
  function agent(id,state={}) {
    const name=state.agent||"Claude Code",target=name==="Codex"?targets[1]:name==="Cursor"?targets[2]:targets[0];
    const tab=state.agentTab??1;
    const actual=state.paused&&tab===0;
    const chosen=state.assignFocus||"commit-guide";
    const rows=tab===1?[["commit-guide","Starcat 受管 · 目标目录空闲",""],["a11y-check","Starcat 受管 · 目标目录空闲",""],["grill-me",state.imported?"Starcat 受管 · 目标目录空闲":"外部来源 · 需要先入库",""]]:tab===2?[["design-review","受管本体缺失","链接异常"]]:actual?[basicList[0]]:[["tdd","外部链接 · 当前可读",""],["commit-guide","Starcat 链接 · 当前可读",""]];
    const {root,p,c}=shell(id,{current:name==="Codex"?"codex":name==="Cursor"?"cursor":"agent",heading:name,agent:true,agentTab:tab,selected:tab===2?"design-review":tab===0?"tdd":chosen,rows,footer:rows.length+" 项 · "+["已覆盖","待分配","需处理"][tab],bar:"使用位置",trail:name});
    if(tab===2){title(p,c,"链接需要修复","design-review 的本体缺失，两个 Agent 入口暂时无法读取。",30,96);button(p,c,"查看修复范围",30,242,136,"go:repair","primary");return root;}
    const selected=tab===0?"tdd":chosen;skillHead(p,c,selected,tab===0?"Magpie 本体 · 外部管理":byId(chosen)[1]+" · Starcat 受管",2);
    section(p,c,"当前目标",30,256,p.width-60,name);
    sourceBox(p,c,298,target.name+" 的使用目录",target.path,tab===0?"已覆盖":"待分配",target.key,"blue");
    text(p,target.also,32,390,p.width-66,26,14,450,c.sub);
    section(p,c,"安装方式",30,454,p.width-60);
    const mode=state.mode||"link";
    [["link","创建软链接","跟随 Starcat 本体更新，多个 Agent 可共用一份内容。"],["copy","实体副本","在该目录保存一份独立文件，可单独修改。"]].forEach(([key,label,detail],i)=>{
      const b=frame(p,label,30,499+i*69,p.width-60,63,null,"mode:"+key);
      if(mode===key)rect(b,"已选方式",0,0,b.width,63,c.selected,7);
      check(b,c,10,17,mode===key,"mode:"+key,true,label);
      text(b,label,48,7,230,23,15,620,c.ink);text(b,detail,48,32,b.width-66,22,13,450,c.sub);
    });
    if(tab===0)footer(p,c,"外部入口保留原管理权",[["查看本体与入口","go:library",143]]);
    else footer(p,c,"本次只写入 1 个物理目录",[[mode==="copy"?"安装 1 份副本":"创建 1 个链接","singleInstall",142,"primary"]]);
    return root;
  }
  function guide() {
    const c=ui.light,W=1440,H=670,root=frame(null,"guide",0,0,W,H,"#F5F7F9");
    rect(root,"标题区",0,0,W,240,"#163B40");
    mark(root,c,"layers",54,46,51,"teal");text(root,"Starcat Direct",122,45,300,30,18,600,"#D5F4E8");
    text(root,"Skill 资料库与商城",52,105,1110,76,54,650,"#FFFFFF");
    text(root,"从找到一份 Skill，到看清它装在哪里、谁在使用。",54,194,1120,30,19,450,"#D0E6DE");
    const cols=[
      ["本机管理","一个名字可以对应多份本体。","R01–R06 · R26–R28","看本体、入口和扫描范围，再核对分配目标。","R20–R22","入库、只卸载一个入口、阅读文件。","library","library"],
      ["商城安装","第一次选目标，之后可以单击安装。","R07–R11","浏览目录、看来源、设置默认、处理冲突。","R19 · R24","同一套目标检查也用于仓库页及一键安装。","store","market"],
      ["维护与恢复","先列影响范围，做完仍能回到原处。","R12–R18","断链、暂停、转实体、移库、版本与评估。","R23 · R25 · R29","首次回退、取消重试和窄窗评估。","restore","repair"]
    ];
    cols.forEach(([head,sub,a,b,d,e,key,route],i)=>{
      const x=54+i*451;const group=frame(root,head,x,286,420,292,null,"go:"+route);
      icon(group,key,0,0,23,c.teal);text(group,head,37,-1,365,32,22,650,c.ink);
      text(group,sub,0,47,414,30,17,500,c.ink);
      [[a,b],[d,e]].forEach(([num,label],j)=>{text(group,num,0,109+j*73,411,20,12,650,c.teal);text(group,label,0,134+j*73,411,29,15,450,c.sub);});
      if(i<2)rect(root,"栏间分隔",x+426,292,1,259,c.line);
    });
    rule(root,c,54,583,1332);text(root,"常规窗口 1440 × 860 pt，R18 和 R29 为 1040 × 700 pt。",54,602,750,30,14,500,c.sub);
    text(root,"商城提供方、版本与操作结果均为演示数据。",809,602,573,30,14,500,c.sub,"right");
    return root;
  }
  /** 收起详情后按剩余宽度重新排列列表，保留选区、页签与阅读位置。 */
  function visibility(board,hidden){
    const list=board.children.find(el=>el.name==="Skill 列表");
    if(!hidden||!list||board.children.some(el=>el.name==="父窗口遮罩"))return board;
    const opts=listConfigs.get(list),left=list.x;
    board.children=board.children.filter(el=>el.name!=="Skill 列表"&&el.name!=="内容与操作");
    listPane(board,opts.compact?ui.dark:ui.light,board.height,{...opts,hidden:true},left,board.width-left);
    return board;
  }
  return {shell,title,skillHead,sourceBox,locationRows,footer,library,agent,guide,bar,navigation,listPane,search,basicList,top,visibility};
})();
if(typeof module!=="undefined")module.exports=SkillWorkspaceBoards;
