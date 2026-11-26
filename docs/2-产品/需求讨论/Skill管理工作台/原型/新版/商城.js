/* 商城目录、商品详情和安装面板。示例提供方和版本固定，已选物理目录决定预检与结果数量。 */
const SkillMarketBoards = (() => {
  const u=typeof require==="function"?require("./界面.js"):SkillUI;
  const work=typeof require==="function"?require("./工作台.js"):SkillWorkspaceBoards;
  const {frame,rect,oval,text,icon,button,pill,mark,rule,check,section,notice,targets}=u;
  const {shell,sourceBox,locationRows,title,footer}=work;
  const products={
    "patch-review":{label:"补丁审查",key:"compare",color:"teal",version:"1.4.0",rev:"a18f34c",sub:"在提交前检查改动范围、遗漏的测试和兼容性影响。"},
    "trace-notes":{label:"调试笔记",key:"notes",color:"violet",version:"2.1.0",rev:"b71c6ae",sub:"把一次调试整理成可重复的步骤、证据和结论。"},
    "api-contract":{label:"接口契约",key:"code",color:"blue",version:"1.3.0",rev:"f70e1c2",sub:"检查接口字段、示例与调用方之间的约定。"}
  };
  function demoDiff(p,x,y,w) {
    const b=frame(p,"补丁审查示例",x,y,w,152);
    rect(b,"代码底色",0,0,w,152,"#173D3C",10,"#44736D");
    rect(b,"文件工具栏",1,1,w-2,34,"#244947",9);
    icon(b,"file",15,10,14,"#A5CBC4");text(b,"validation.swift",39,2,w-110,30,13,500,"#D4E9DD","left",true);
    text(b,"+1  −1",w-92,2,70,30,12,600,"#C3DFD2","right",true);
    text(b,"func accepts(_ value: Int) -> Bool {",15,44,w-32,20,13,400,"#D4E9DD","left",true);
    rect(b,"删除行",10,69,w-20,25,"#3F4139",4);text(b,"−    return value > 0",16,68,w-36,26,13,500,"#F8C4AD","left",true);
    rect(b,"新增行",10,99,w-20,25,"#245548",4);text(b,"+    return value >= 0",16,98,w-36,26,13,500,"#A9E6BB","left",true);
    text(b,"}",16,126,60,22,13,500,"#D4E9DD","left",true);
  }
  function market() {
    const {root,p,c}=shell("market",{wide:true,current:"market",bar:"Skill 商城",trail:"Fieldwork 示例目录"});
    title(p,c,"Skill 商城","从外部目录发现 Skill，安装到常用 Agent。",37,87);
    const find=frame(p,"搜索商城",p.width-339,104,304,34,null,"searchMarket");work.search(find,c,"搜索名称、用途或提供方",0,0,304);
    const w=p.width-74, hero=frame(p,"精选补丁审查",37,194,w,239);
    rect(hero,"精选背景",0,0,w,239,"#214C49",14);
    icon(hero,"compare",26,25,23,"#B9E3D0");text(hero,"Fieldwork Lab",61,21,325,30,14,600,"#CAE8D8");
    text(hero,"补丁审查",26,66,500,62,43,650,"#FFFFFF");
    text(hero,"提交之前，先看一眼改动会影响什么。",28,137,520,32,18,450,"#E1F1E8");
    button(hero,c,"查看 Skill",28,185,116,"go:product","normal");
    demoDiff(hero,w-443,45,395);
    section(p,c,"浏览目录",37,472,w,"Fieldwork Lab · 3 项");
    [["patch-review","代码审查"],["trace-notes","调试"],["api-contract","接口设计"]].forEach(([name,category],i)=>{
      const item=products[name],y=520+i*84,b=frame(p,item.label,37,y,w,79);
      mark(b,c,item.key,2,12,50,item.color);
      const hit=frame(b,"查看 "+name,67,0,w-268,77,null,"product:"+name);
      text(hit,name,0,9,hit.width,27,17,650,c.ink);text(hit,item.sub,0,40,hit.width,23,14,450,c.sub);
      text(b,category,w-268,11,128,25,13,550,c.sub);text(b,"v"+item.version,w-268,39,128,22,12,450,c.sub);
      button(b,c,"安装",w-83,22,80,"install:"+name,"normal");rule(b,c,0,78,w);
    });
    return root;
  }
  function product(id,state={}) {
    const name=id==="quick"?"trace-notes":state.product||"patch-review",item=products[name]||products["patch-review"];
    const {root,p,c}=shell(id,{wide:true,current:"market",bar:"Skill 商城",back:"market",trail:"Fieldwork 示例目录"});
    const quick=id==="quick"||state.hasDefaults, selected=state.targets||[true,true,false];
    mark(p,c,item.key,42,105,82,item.color);text(p,item.label,148,101,654,50,35,650,c.ink);
    text(p,name+"  ·  Fieldwork Lab",150,159,605,30,16,500,c.sub);
    const bx=p.width-251;
    button(p,c,quick?"一键安装":"安装…",bx,123,147,quick?"quickInstall:"+name:"install:"+name,"primary","download",36);
    button(p,c,"选项",bx+154,123,66,"options:"+name);
    rule(p,c,40,221,p.width-80);
    const split=p.width-393;
    text(p,"关于这份 Skill",42,259,split-70,37,23,650,c.ink);
    text(p,item.sub,42,314,split-75,33,17,450,c.ink);
    if(name==="patch-review")demoDiff(p,43,376,Math.min(598,split-66));
    else{
      section(p,c,name==="trace-notes"?"调试记录格式":"核对接口约定",43,381,split-84);
      (name==="trace-notes"?["复现条件和观察到的行为","可重复执行的最小检查","根因、修复和验证结果"]:["字段与类型","边界值与错误响应","对旧调用方的影响"]).forEach((v,i)=>{
        icon(p,["scan","check","notes"][i],45,435+i*43,17,c.teal);text(p,v,76,427+i*43,split-102,30,15,500,c.ink);
      });
    }
    section(p,c,"包含文件",42,575,split-75);
    [["SKILL.md","使用说明"],["references/checklist.md","核对清单"]].forEach(([a,b],i)=>{
      icon(p,"file",45,626+i*44,16,c.sub);text(p,a,75,615+i*44,340,34,14,500,c.ink,"left",true);
      text(p,b,split-171,615+i*44,123,34,13,450,c.sub,"right");rule(p,c,43,656+i*44,split-89);
    });
    rect(p,"元信息分隔线",split,255,1,478,c.line);
    section(p,c,"来源与版本",split+31,262,327);
    [["提供方","Fieldwork Lab · 示例"],["版本","v"+item.version],["提交",item.rev],["安装本体","Starcat 资料库"]].forEach(([a,b],i)=>{
      text(p,a,split+32,311+i*42,85,27,13,450,c.sub);
      text(p,b,split+124,311+i*42,228,27,14,600,c.ink);
    });
    rule(p,c,split+32,492,322);section(p,c,quick?"默认安装目标":"安装目标",split+32,521,325);
    const dest=quick?targets.filter((t,i)=>selected[i]).map(t=>t.name).join("、"):"首次安装时选择 Agent";
    text(p,dest,split+32,564,330,30,15,550,c.ink);
    text(p,quick?(state.mode==="copy"?"实体副本 · 每个目录独立保存":"软链接 · 共用一个受管本体"):"可选软链接或独立实体副本。",split+32,600,330,27,13,450,c.sub);
    if(quick)button(p,c,"更改默认目标…",split+32,646,140,"options:"+name);
    footer(p,c,quick?"安装前会检查每个目标目录，遇到冲突时显示受影响的目录。":"首次设置可以记为默认，供其他商城 Skill 使用。",[]);
    return root;
  }
  function sheet(root,c,heading,subtitle,w,h,cancel) {
    rect(root,"父窗口遮罩",0,0,root.width,root.height,"#101C2B40");
    const b=frame(root,heading,(root.width-w)/2,(root.height-h)/2-3,w,h);b.clip=true;b.cornerRadius=13;
    rect(b,"面板外框",0,0,w,h,c.page,13,c.line);
    text(b,heading,29,20,w-100,42,26,650,c.ink);
    text(b,subtitle,30,66,w-63,28,14,450,c.sub);
    const close=frame(b,"关闭",w-50,20,30,30,null,cancel);oval(close,"关闭底色",4,4,22,22,c.tint);icon(close,"close",7,7,16,c.sub,2.1);
    rule(b,c,0,109,w);
    return b;
  }
  function setup(state={}) {
    const name=state.product||"patch-review",item=products[name],selected=state.targets||[true,true,false],mode=state.mode||"link";
    const root=product("product",{...state,product:name}),c=u.light;root.name="setup";
    const b=sheet(root,c,"安装 "+name,"Fieldwork Lab  ·  v"+item.version+"  ·  "+item.rev,706,684,"go:product");
    section(b,c,"安装到",30,125,646,selected.filter(Boolean).length+" 个物理目录");
    targets.forEach((target,i)=>{
      const row=frame(b,target.name,27,162+i*65,651,61,null,"target:"+i);
      if(selected[i])rect(row,"选中目录",0,0,651,61,c.selected,7);
      check(row,c,9,18,selected[i],"target:"+i,false,target.name);icon(row,target.key,46,13,17,c.sub);
      text(row,target.name,75,4,536,26,15,600,c.ink);
      text(row,target.path+"   ·   "+target.also,75,31,554,22,12,450,c.sub);
    });
    section(b,c,"安装方式",30,369,646);
    [["link","创建软链接","多个 Agent 共用 Starcat 资料库中的本体。"],["copy","实体副本","给每个选中的目标写入一份可独立修改的文件。"]].forEach(([key,label,desc],i)=>{
      const a=frame(b,label,29,405+i*58,647,55,null,"mode:"+key);
      check(a,c,2,12,mode===key,"mode:"+key,true,label);
      text(a,label,38,1,597,25,15,600,c.ink);text(a,desc,38,27,597,21,13,450,c.sub);
    });
    rule(b,c,30,533,646);const remember=frame(b,"记住安装设置",28,548,640,35,null,"remember");
    check(remember,c,0,5,state.remember!==false,"remember",false,"记住选择");text(remember,"将这些目标和安装方式设为我的默认值",35,0,593,35,14,550,c.ink);
    const count=selected.filter(Boolean).length;
    footer(b,c,"将在 Starcat 资料库保存一份本体",[["取消","go:product",76],[count?"安装到 "+count+" 个目录":"选择目标",count?"confirmStore":null,147,count?"primary":"disabled"]]);
    return root;
  }
  function installed(state={}) {
    const name=state.product||"patch-review",selected=state.targets||[true,true,false],mode=state.mode||"link";
    const {root,p,c}=shell("installed",{bar:"使用位置",selected:null,heading:"最近安装",rows:[[name,"Fieldwork Lab · Starcat 受管",""]],footer:"1 项 · 本次安装"});
    const item=products[name]||products["patch-review"], result=state.conflictResult;
    const count=result?Number(selected[1]):selected.filter(Boolean).length;
    mark(p,c,item.key,30,93,60,item.color);
    text(p,name,108,86,p.width-145,45,30,650,c.ink);text(p,"Fieldwork Lab · v"+item.version,109,135,p.width-145,25,14,500,c.sub);
    notice(p,c,30,191,p.width-60,result?(count?"已补装 1 个目录，Cursor 冲突待处理":"已完成检查，Cursor 冲突待处理"):"已安装到 "+count+" 个目录",result?(selected[0]?"Claude Code 已有相同内容，Cursor 保留原文件。":"Cursor 保留原文件。"):mode==="copy"?"受管本体已入库，选中的目录各保存了独立文件。":"受管本体已入库，所选 Agent 已可读取。",result?"warn":"good");
    section(p,c,"本体",30,291,p.width-60);sourceBox(p,c,328,"Starcat 资料库","Skills / "+name,"Starcat 受管","box","blue");
    section(p,c,"实际使用位置",30,441,p.width-60,result?"逐目录回读":count+" 个目录");
    const rows=targets.flatMap((t,i)=>{
      if(result)return selected[i]?[[i===2?"attention":i===1&&mode!=="copy"?"link":"copy",t.name,t.path+"/"+name,i===0?"同内容 · 外部":i===1?"已创建":"同名冲突",i===2?"warn":i===1?"good":"neutral"]]:[];
      return selected[i]?[[mode==="copy"?"copy":"link",t.name,t.path+"/"+name+"   ·   "+t.also,mode==="copy"?"受管副本":"受管链接","good"]]:[];
    });
    locationRows(p,c,487,rows,{rowH:69});
    footer(p,c,"结果按物理入口核对",[["返回商城","go:market",103],["浏览调试笔记","anotherProduct",138,"primary"]]);
    return root;
  }
  function conflict(repo=false,state={}) {
    const name="patch-review",c=u.light;
    const selected=repo?[true,true,true]:(state.targets||[true,true,true]),copy=!repo&&state.mode==="copy";
    const writeCount=Number(selected[1]),same=Number(selected[0]);
    const next=copy?"写入 1 份副本":"创建 1 个链接";
    let root,b;
    if(repo){
      root=frame(null,"repo",0,0,1440,860,c.list);
      const backdrop=frame(root,"仓库详情",0,0,1440,860,c.page);
      rect(backdrop,"主窗口侧栏",0,0,222,860,c.rail);
      ["#FA625B","#F8BD4F","#36C74E"].forEach((v,i)=>oval(backdrop,"窗口控制",18+i*20,24,12,12,v));
      text(backdrop,"我的 Stars",24,85,185,40,23,650,c.ink);
      [["library","全部仓库"],["clock","最近查看"],["tag","标签"]].forEach(([g,s],i)=>{icon(backdrop,g,25,166+i*43,17,c.sub);text(backdrop,s,57,156+i*43,130,32,14,550,c.ink);});
      text(backdrop,"Fieldwork Lab / agent-skills",254,19,750,40,20,650,c.ink);
      text(backdrop,"agent-skills",265,132,770,48,32,650,c.ink);text(backdrop,"Fieldwork Lab · 示例仓库",266,196,733,28,16,450,c.sub);
      button(backdrop,c,"查看仓库 Skill…",266,259,154,"openRepo","normal","box");
      if(state.repoClosed)return root;
      b=sheet(root,c,"安装仓库 Skill","Fieldwork Lab / agent-skills  ·  skills/patch-review  ·  提交 a18f34c",870,681,"closeRepo");
    }else{
      root=product("product",{product:name,hasDefaults:true});root.name="conflict";
      b=sheet(root,c,"一个目标有同名内容","patch-review  ·  所选目标为 "+targets.filter((t,i)=>selected[i]).map(t=>t.name).join("、"),870,681,"go:product");
    }
    section(b,c,"本体与安装方式",30,133,b.width-60);
    text(b,"Starcat 资料库已有相同内容  ·  复用现有本体  ·  "+(copy?"实体副本":"创建软链接"),30,175,b.width-67,26,15,550,c.ink);
    rule(b,c,30,223,b.width-60);section(b,c,repo&&state.repoDone?"逐目录结果":"逐目录预检",30,244,b.width-60,selected.filter(Boolean).length+" 个目录 · "+(repo&&state.repoDone?"已新建 1 项":"需新建 "+writeCount+" 项"));
    locationRows(b,c,290,[
      ["check","Claude Code","~/.claude/skills/patch-review  ·  外部文件完整内容相同","已覆盖","good"],
      [copy?"copy":"link","Codex","~/.agents/skills/patch-review  ·  Cline、OpenCode、Pi 共读",repo&&state.repoDone?"已创建":copy?"将写入副本":"将创建链接",repo&&state.repoDone?"good":"blue"],
      ["attention","Cursor","~/.cursor/skills/patch-review  ·  同名实体的文件内容不同","保留原文件","warn"]
    ].filter((row,i)=>selected[i]),{rowH:77});
    if(repo&&state.repoDone){
      notice(b,c,30,540,b.width-60,"Codex 链接已创建并回读","Cursor 的原文件保留，可以继续浏览当前仓库。","good");
      footer(b,c,"覆盖 2 / 3 个所选目录",[["返回仓库","closeRepo",105],["查看使用位置","repoLocations",138,"primary"]]);
    }else{
      notice(b,c,30,540,b.width-60,writeCount?"可继续安装到 Codex":"所选目录没有待写入项","Cursor 的冲突保持待处理，可稍后从使用位置比较。","warn");
      footer(b,c,"已覆盖 "+same+" 个 · 冲突 1 个",[["取消",repo?"closeRepo":"go:product",76],[writeCount?next:"查看使用位置",repo?"do:repo":"confirmConflict",138,"primary"]]);
    }
    return root;
  }
  return {market,product,sheet,setup,installed,conflict,products};
})();
if(typeof module!=="undefined")module.exports=SkillMarketBoards;
