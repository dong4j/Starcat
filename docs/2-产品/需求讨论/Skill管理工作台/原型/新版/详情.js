/* 版本候选、评估报告及受管入口。单项维护动作从具体目录发起，读者可以一直看到操作范围。 */
const SkillInspectBoards=(()=>{
  const u=typeof require==="function"?require("./界面.js"):SkillUI;
  const w=typeof require==="function"?require("./工作台.js"):SkillWorkspaceBoards;
  const market=typeof require==="function"?require("./商城.js"):SkillMarketBoards;
  const {frame,rect,text,icon,mark,button,pill,rule,section,notice,segments}=u;
  const {shell,title,skillHead,sourceBox,locationRows,footer}=w;
  function version(id,state={}) {
    const empty=id==="rollback",updated=state.updated===true,rolling=!!state.rollbackReview;
    const name=empty?state.focus||"release-notes":"api-contract";
    const external=["tdd","grill-me"].includes(name);
    const {root,p,c}=shell(id,{current:empty?"library":"version",heading:empty?"全部 Skill":"可更新",selected:name,rows:empty?w.basicList:[["api-contract","Starcat 受管 · 有来源候选","可更新"]],footer:empty?"8 项 · 同内容来源已合并":"1 项 · 可核验的来源更新",bar:"版本",trail:name});
    skillHead(p,c,name,empty?u.byId(name)[1]+(external?" · 外部发现":" · Starcat 受管"):"接口契约检查 · Fieldwork Lab",3);
    if(empty){
      section(p,c,"当前版本",30,253,p.width-60);
      sourceBox(p,c,295,external?"外部库当前内容":"本机初始版本",name+" / SKILL.md",external?"外部管理":"已入库","clock","violet");
      rect(p,"无回退历史",30,431,p.width-60,183,c.tint,9);
      icon(p,"restore",55,460,25,c.sub);text(p,"暂无可回退的版本",100,453,p.width-161,39,20,650,c.ink);
      text(p,external?"将具体来源加入资料库后，可建立 Starcat 的版本基线。":"第一次应用来源更新后，Starcat 会保存更新前的本体。",100,517,p.width-157,29,15,450,c.sub);
      text(p,"届时可在这里比较差异并回退。",100,558,p.width-157,28,15,450,c.sub);
      footer(p,c,"当前只保存了一个版本。",[["回退",null,81,"disabled"]]);return root;
    }
    section(p,c,rolling?"回退预览":updated?"当前版本":"更新预览",30,248,p.width-60,"已核对来源与本机内容");
    text(p,rolling?"v1.3.0  →  v1.2.0":updated?"v1.3.0 已应用":"v1.2.0  →  v1.3.0",30,289,p.width-60,46,27,650,c.ink);
    text(p,rolling?"当前 f70e1c2  ·  上一版 42e91a0":"本机 42e91a0  ·  来源 f70e1c2",30,345,p.width-60,25,14,450,c.sub);
    const diff=frame(p,"文件差异",30,398,p.width-60,131);
    rect(diff,"差异边框",0,0,diff.width,131,c.tint,7,c.line);
    icon(diff,"file",13,13,16,c.sub);text(diff,"SKILL.md",43,7,340,29,14,550,c.ink,"left",true);
    [[c.rose,c.red,rolling?"−  Validate required and optional fields.":"−  Validate required fields."],[c.mint,c.good,rolling?"+  Validate required fields.":"+  Validate required and optional fields."]].forEach(([bg,fg,line],i)=>{
      rect(diff,"差异行",9,46+i*36,diff.width-18,31,bg,3);text(diff,line,18,46+i*36,diff.width-38,31,13,500,fg,"left",true);
    });
    section(p,c,"对 Agent 的影响",30,563,p.width-60);
    locationRows(p,c,604,[["link","Codex 等 · 共享入口","将立即读到"+(rolling?"回退后的":"更新后的")+"本体。","1 个链接","blue"],["copy","Claude Code · 实体副本","保留安装时的独立内容，可以另行比较。","1 份副本","neutral"]],{rowH:64});
    footer(p,c,updated&&!rolling?"上一版已保存，可核对后回退。":state.rolledBack?"已回退至 v1.2.0，共享入口已回读。":"操作前后都将核对本体和目标目录。",rolling?[["取消","do:cancelRollback",78],["回退到 v1.2.0","do:rollback",144,"primary"]]:updated?[["预览回退…","do:showRollback",133]]:[["应用 v1.3.0","do:update",131,"primary"]]);
    return root;
  }
  function evaluation(state={}) {
    const root=managed(),c=u.light;root.name="evaluation";
    const b=market.sheet(root,c,"Skill 评估","commit-guide · 本地评估",920,686,"go:managed");
    const quick=state.check==="quick",complete=!quick&&state.ranStatic;
    segments(b,c,["快速检查","静态安全"],quick?0:1,29,133,260,["check:quick","check:static"]);
    const left=frame(b,"检查列表",29,203,245,352);
    text(left,"检查项目",0,0,225,28,16,650,c.ink);
    rect(left,"已选检查",0,52,229,74,c.selected,7);
    icon(left,quick?"file":"shield",11,67,17,c.blue);text(left,quick?"文件清单":"静态扫描",39,60,180,26,15,600,c.ink);
    text(left,quick?"已完成，有发现":complete?"已完成":"未完整完成",39,89,178,22,12,500,quick||complete?c.good:c.warn);
    rect(b,"检查与报告分隔线",287,207,1,328,c.line);
    section(b,c,"检查结果",315,205,574);
    notice(b,c,315,250,574,quick?"检查完成，发现 1 项":complete?"静态检查已完成":"静态安全检查未完整完成",quick?"成功读取 4 个文件。":complete?"演示扫描器已检查样本中的 4 个文件。":"本机未找到所需扫描工具，本次未生成安全结论。",quick||complete?"good":"warn");
    text(b,quick?"发现":complete?"覆盖范围":"未完成原因",315,349,555,27,16,600,c.ink);
    text(b,quick?"SKILL.md 缺少可选的使用示例。":complete?"已核对本次演示文件清单。":"静态扫描器未能运行。",315,396,554,31,16,450,c.ink);
    text(b,quick?"可补充示例后重新运行本地检查。":complete?"结果可从报告导出。":state.scanner?"已选演示扫描器，可重新检查。":"选择本地工具后，重新运行此检查。",315,440,554,30,15,450,c.sub);
    if(!quick)button(b,c,"选择本地工具…",315,494,153,"toolPicker");
    rule(b,c,30,575,860);text(b,"报告包含每项检查的完成状态、发现和原因。",31,581,850,28,13,450,c.sub);
    footer(b,c,"检查在本机执行",[["导出报告…","exportReport",118],["重新检查","runCheck",107,"primary"]]);return root;
  }
  function managed(state={}) {
    const name=state.focus||"commit-guide",mode=state.mode||"link",isCopy=!!state.materialized||!!state.single&&mode==="copy",paused=!!state.paused;
    const {root,p,c}=shell("managed",{bar:"使用位置",selected:name,trail:"Starcat 受管"});
    skillHead(p,c,name,u.byId(name)[1]+" · Starcat 受管",2,["更多…","moreManaged",78]);
    section(p,c,"本体",30,254,p.width-60);
    sourceBox(p,c,294,"Starcat 资料库","Skills / "+name,"Starcat 受管","box","blue");
    section(p,c,"已分配的入口",30,412,p.width-60,"按物理目录显示");
    const nameOne=state.agent||"Claude Code",target=u.targets.find(t=>t.name===nameOne)||u.targets[0];
    const rows=[
      [isCopy?"copy":paused?"pause":"link",nameOne,target.path+"/"+name+"   ·   "+target.also,isCopy?"独立副本":paused?"已暂停":"受管链接",paused?"warn":"good"],
      ["link","共享目录 · Codex 等","~/.agents/skills/"+name+"   ·   Cline、OpenCode、Pi 共读",state.uninstalled?"已卸载":"受管链接",state.uninstalled?"neutral":"good"]
    ];
    if(state.single&&state.uninstalled)rows[0]=["folder",nameOne,target.path+"/"+name,"已卸载","neutral"];
    locationRows(p,c,454,rows.slice(0,1),{rowH:61});
    if(state.single&&state.uninstalled)text(p,"库中仍保留受管本体。",68,529,p.width-112,30,13,450,c.sub);
    else if(paused)button(p,c,"恢复此入口",68,529,112,"do:resume","normal","restore");
    else if(!isCopy){button(p,c,"暂停此入口",68,529,121,"do:pause","normal","pause");button(p,c,"转为实体副本…",202,529,159,"go:material","normal","copy");}
    else text(p,"此副本可以独立编辑。",68,529,p.width-110,31,13,450,c.sub);
    if(!state.single)locationRows(p,c,601,rows.slice(1),{rowH:61});
    if(!state.uninstalled)button(p,c,"从此目录卸载…",68,state.single?592:677,152,"go:uninstall","normal","unlink");
    footer(p,c,state.note||"只管理经回执和当前文件核对的入口。",[["评估…","go:evaluation",84],["查看分配对照","go:matrix",127]]);return root;
  }
  function overview(state={}) {
    const name=state.focus||"tdd",item=u.byId(name);
    const {root,p,c}=shell("overview",{bar:"说明",selected:name,trail:name==="tdd"?"Magpie":name==="grill-me"?"外部资料库":"Starcat 资料库"});
    skillHead(p,c,name,item[1],0,["查看使用位置","tab:"+name+",locations",132]);
    if(name!=="tdd"){
      text(p,item[1],32,269,p.width-65,49,27,650,c.ink);
      text(p,"从 SKILL.md 查看使用范围、输入要求和操作步骤。",32,343,p.width-65,30,16,450,c.ink);
      footer(p,c,"SKILL.md · 16 pt",[["浏览全部文件","tab:"+name+",files",132]]);return root;
    }
    text(p,"测试驱动开发",32,269,p.width-65,49,27,650,c.ink);
    ["用一小步可观察的行为推进实现。先写测试，看到它失败，","补上刚好足够的代码，再在测试保护下整理结构。"].forEach((s,i)=>text(p,s,32,343+i*34,p.width-65,29,16,450,c.ink));
    section(p,c,"一次迭代",32,458,p.width-65);
    locationRows(p,c,502,[
      ["scan","写下预期","用一个失败的测试描述目标行为。",""],
      ["check","实现行为","让这一个测试通过。",""],
      ["restore","整理代码","保留行为，改进命名、组织和重复逻辑。",""]
    ],{rowH:64});
    footer(p,c,"SKILL.md · 16 pt",[["浏览全部文件","go:files",132]]);return root;
  }
  function scan() {
    const {root,p,c}=shell("scan",{wide:true,bar:"本机扫描",back:"library"});
    title(p,c,"本机扫描范围","按物理位置发现内容，再核对哪些 Agent 可以读取。",36,92);
    const width=p.width-72;
    section(p,c,"Agent 使用目录",36,205,width,"示例位置");
    locationRows(p,c,250,[["folder","共享目录","~/.agents/skills  ·  Codex、Cline、OpenCode、Pi","共享入口","blue"],["folder","Claude Code","~/.claude/skills  ·  OpenCode 也读取此目录","Agent 目录"],["folder","Cursor","~/.cursor/skills","Agent 目录"]],{x:36,width,rowH:61});
    section(p,c,"外部资料库",36,464,width,"发现与入库来源");
    locationRows(p,c,504,[["box","CC Switch","~/.cc-switch/skills","只读发现","neutral","go:sources"],["box","Magpie","~/.config/magpie/library/skills  ·  自定义配置目录时使用 XDG_CONFIG_HOME","只读发现","neutral","go:library"]],{x:36,width,rowH:64});
    notice(p,c,36,666,width,"9 个目录未完整扫描","暂不可读取的位置保留上次状态，恢复访问后可分别重新检测。","warn","openAccess","查看目录");
    footer(p,c,"已确认失效的记录可在「需要处理」中复查。",[["查看本机 Skill","go:library",130,"primary"]]);return root;
  }
  function compactReport(state={}) {
    const {root,p,c}=shell("compactReport",{w:1040,h:700,dark:true,compact:true,selected:"commit-guide",bar:"使用位置",rows:w.basicList.slice(0,6),rowH:68});
    skillHead(p,c,"commit-guide","提交说明 · Starcat 受管",2);
    const b=market.sheet(root,c,"Skill 评估","commit-guide · 本地评估",864,596,"go:compact");
    const quick=state.check==="quick";
    segments(b,c,["快速检查","静态安全"],quick?0:1,28,130,254,["check:quick","check:static"]);
    notice(b,c,28,191,808,quick?"检查完成，发现 1 项":"静态安全检查未完整完成",quick?"成功读取 4 个文件。":"缺少本地扫描工具，本次未生成安全结论。",quick?"good":"warn");
    section(b,c,"检查明细",28,295,808,"1 项");
    locationRows(b,c,343,[[quick?"file":"shield",quick?"文件清单":"静态扫描",quick?"SKILL.md 缺少可选的使用示例。":"扫描器未运行，可在评估设置中指定可执行文件。",quick?"有发现":"未完整","warn"]],{x:28,width:808,rowH:82});
    text(b,"报告记录检查状态、覆盖范围和未完成原因。",29,463,805,27,14,450,c.sub);
    footer(b,c,"本地报告",[["导出报告…","exportReport",121],["完成","go:compact",84,"primary"]]);return root;
  }
  return {version,evaluation,managed,overview,scan,compactReport};
})();
if(typeof module!=="undefined")module.exports=SkillInspectBoards;
