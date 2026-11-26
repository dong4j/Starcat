/* 原型的共用画板组件。坐标使用 macOS 逻辑点，文字、图形、按钮和表格行各有独立图层。 */
const SkillUI = (() => {
  const light = {
    page:"#FFFFFF", rail:"#F1F3F6", list:"#FAFBFC", bar:"#FBFCFD", tint:"#F5F7FA",
    ink:"#202329", sub:"#5C6571", line:"#DCE1E7", blue:"#135FBE", solid:"#0965CB",
    selected:"#E4EFFD", rim:"#ADCDF5", good:"#17684F", mint:"#E1F2EA",
    warn:"#805110", sand:"#FFF1D6", red:"#AA343B", rose:"#FCE9E8",
    purple:"#5F4B87", lilac:"#EEE9F6", teal:"#08675F", aqua:"#DEF1ED", white:"#FFFFFF"
  };
  const dark = {
    page:"#25272B", rail:"#1D2024", list:"#212429", bar:"#282B30", tint:"#2D3137",
    ink:"#F1F3F6", sub:"#B1BAC5", line:"#424950", blue:"#9EC8FF", solid:"#145DAD",
    selected:"#203C5B", rim:"#426383", good:"#8DD6B1", mint:"#233D32",
    warn:"#F5CE88", sand:"#3D3323", red:"#FFAFAD", rose:"#482E33",
    purple:"#DBBFFF", lilac:"#382F48", teal:"#97DACE", aqua:"#193D3C", white:"#FFFFFF"
  };
  const symbols = {
    library:"M3 4h4v16H3z M10 4h4v16h-4z M16 6l3-1 3 14-3 1z",
    update:"M3 10a9 9 0 0 1 15-5l3 3 M21 3v5h-5 M21 14a9 9 0 0 1-15 5l-3-3 M3 21v-5h5",
    attention:"M10.3 4.5a2 2 0 0 1 3.4 0l7.5 13a2 2 0 0 1-1.7 3H4.5a2 2 0 0 1-1.7-3z M12 9v5 M12 17h.01",
    store:"M3 9l2.5-5h13L21 9 M4 12v8h16v-8 M3 9a3 3 0 0 0 6 0 3 3 0 0 0 6 0 3 3 0 0 0 6 0 M9 20v-6h6v6",
    folder:"M3 6a1 1 0 0 1 1-1h5l2 2h9a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z",
    sidebar:"M4 4h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1z M9 4v16",
    inspector:"M4 4h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1z M15 4v16",
    grid:"M3 4h18v16H3z M3 9h18 M3 14h18 M10 4v16 M16 4v16",
    search:"M16 10a6 6 0 1 1-12 0 6 6 0 0 1 12 0z M15 15l6 6",
    plus:"M12 5v14 M5 12h14", down:"M6 9l6 6 6-6", next:"M9 6l6 6-6 6",
    back:"M15 6l-6 6 6 6", arrow:"M4 12h16 M14 6l6 6-6 6",
    check:"M4 12l5 5L20 6", swap:"M3 7h17l-4-4 M21 17H4l4 4",
    link:"M10 13a4 4 0 0 0 6 0l4-4a4 4 0 0 0-6-6l-2 2 M14 11a4 4 0 0 0-6 0l-4 4a4 4 0 0 0 6 6l2-2",
    unlink:"M9 6l2-2a5 5 0 0 1 7 7l-2 2 M15 18l-2 2a5 5 0 0 1-7-7l2-2 M3 3l18 18",
    copy:"M8 8h12v13H8z M16 5V3H4v14h2", pause:"M8 4v16 M16 4v16",
    play:"M7 4l12 8-12 8z", box:"M3 7l9-5 9 5v10l-9 5-9-5z M3 7l9 5 9-5 M12 12v10",
    test:"M8 3h8 M10 3v6l-6 10a1 1 0 0 0 1 2h14a1 1 0 0 0 1-2L14 9V3 M7 15h10",
    notes:"M5 3h10l4 4v14H5z M14 3v5h5 M8 12h8 M8 16h6",
    code:"M8 7l-5 5 5 5 M16 7l5 5-5 5 M14 4l-4 16",
    branch:"M7 8v8 M17 8c0 6-10 2-10 8 M10 5a3 3 0 1 1-6 0 3 3 0 0 1 6 0z M10 19a3 3 0 1 1-6 0 3 3 0 0 1 6 0z M20 5a3 3 0 1 1-6 0 3 3 0 0 1 6 0z",
    book:"M3 4c4-1 7 0 9 2 2-2 5-3 9-2v14c-4-1-7 0-9 2-2-2-5-3-9-2z M12 6v14",
    agent:"M3 4h18v14H3z M8 21h8 M12 18v3 M7 8l3 3-3 3 M13 14h3",
    inspect:"M2 12s4-7 10-7 10 7 10 7-4 7-10 7-10-7-10-7z M15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0z",
    globe:"M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0z M3 12h18 M12 3c5 5 5 13 0 18-5-5-5-13 0-18z",
    sliders:"M3 7h8 M15 7h6 M3 17h3 M10 17h11 M11 4v6 M7 14v6",
    clock:"M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0z M12 7v5l4 2",
    shield:"M12 2l8 3v6c0 5-4 9-8 11-4-2-8-6-8-11V5z M8 12l3 3 5-6",
    trash:"M4 6h16 M9 6V3h6v3 M6 6l1 15h10l1-15 M10 10v7 M14 10v7",
    close:"M8 8l8 8 M16 8l-8 8", download:"M12 3v12 M7 10l5 5 5-5 M4 16v4h16v-4",
    file:"M6 3h8l5 5v13H6z M14 3v5h5", filter:"M4 5h16l-6 7v6l-4 2v-8z",
    layers:"M2 8l10-5 10 5-10 5z M3 12l9 5 9-5 M3 16l9 5 9-5",
    list:"M8 6h13 M8 12h13 M8 18h13 M3 6h.1 M3 12h.1 M3 18h.1",
    more:"M5 12h.2 M12 12h.2 M19 12h.2", restore:"M3 5v6h6 M4 11a8 8 0 1 1 2 7 M12 8v5l3 2",
    cursor:"M4 3l15 9-7 1.5L9 20z", claude:"M12 2v20 M2 12h20 M5 5l14 14 M5 19L19 5 M8 3l8 18 M3 16l18-8",
    codex:"M5 7l4 5-4 5 M12 17h7", compare:"M4 4h6v16H4z M14 4h6v16h-6z",
    tag:"M3 3h8l10 10-8 8L3 11z M7 7h.1", scan:"M3 8V4h5 M16 4h5v4 M21 16v4h-5 M8 20H3v-4 M3 12h18"
  };
  function node(parent,type,name,x,y,width,height,attrs={}) {
    const item={type,name,x,y,width,height,...attrs};
    if(type==="frame") item.children=[];
    if(parent) parent.children.push(item);
    return item;
  }
  const frame=(p,n,x,y,w,h,fill,action)=>node(p,"frame",n,x,y,w,h,{...(fill?{fill}:{}),...(action?{action}:{})});
  const rect=(p,n,x,y,w,h,fill,r=0,stroke)=>node(p,"rectangle",n,x,y,w,h,{fill,cornerRadius:r,...(stroke?{stroke,strokeWidth:1}:{})});
  const oval=(p,n,x,y,w,h,fill)=>node(p,"ellipse",n,x,y,w,h,{fill});
  const text=(p,value,x,y,w,h,size=14,weight=400,color=light.ink,align="left",mono=false)=>node(p,"text",value,x,y,w,h,{content:value,size,weight,color,align,mono});
  function icon(p,key,x,y,size,color,sw=1.65) {
    if(!symbols[key]) throw Error("未知图标 "+key);
    return node(p,"path","图标 · "+key,x,y,size,size,{geometry:symbols[key],stroke:color,strokeWidth:sw,viewBox:[0,0,24,24]});
  }
  function button(p,c,label,x,y,w,action,kind="normal",key=null,h=32) {
    const b=frame(p,label,x,y,w,h,null,action);
    const isSolid=kind==="primary"||kind==="danger";
    if(kind!=="link") rect(b,"按钮底色",0,0,w,h,isSolid?(kind==="danger"?c.red:c.solid):kind==="disabled"?c.tint:c.page,7,isSolid||kind==="disabled"?null:c.line);
    const fg=isSolid?c.white:kind==="link"?c.blue:kind==="disabled"?c.sub:c.ink;
    if(key)icon(b,key,11,(h-15)/2,15,fg);
    text(b,label,key?30:3,0,w-(key?36:6),h,13,kind==="link"||isSolid?600:500,fg,"center");
    return b;
  }
  function tool(p,c,name,key,x,y,action,active=false) {
    const b=frame(p,name,x,y,32,30,null,action);
    if(active)rect(b,"已选",0,0,32,30,c.selected,6);
    icon(b,key,7,6,18,active?c.blue:c.sub);
    return b;
  }
  function pill(p,c,label,x,y,w,tone="neutral") {
    const colors={neutral:[c.tint,c.sub],blue:[c.selected,c.blue],good:[c.mint,c.good],warn:[c.sand,c.warn],red:[c.rose,c.red],violet:[c.lilac,c.purple]};
    const [bg,fg]=colors[tone];rect(p,label+" 状态",x,y,w,23,bg,6);text(p,label,x+3,y,w-6,23,12,600,fg,"center");
  }
  function mark(p,c,key,x,y,size,tone="teal") {
    const pairs={teal:[c.aqua,c.teal],blue:[c.selected,c.blue],violet:[c.lilac,c.purple],gold:[c.sand,c.warn],green:[c.mint,c.good],red:[c.rose,c.red],gray:[c.tint,c.sub]};
    const [bg,fg]=pairs[tone];rect(p,"Skill 图标底",x,y,size,size,bg,Math.max(6,Math.round(size*.22)));icon(p,key,x+size*.22,y+size*.22,size*.56,fg,1.7);
  }
  const rule=(p,c,x,y,w)=>rect(p,"分隔线",x,y,w,1,c.line);
  function check(p,c,x,y,on,action,radio=false,label="选择") {
    const el=frame(p,label,x,y,24,24,null,action);
    if(radio){oval(el,"选项",3,3,18,18,on?c.solid:c.line);oval(el,"选项中心",on?9:4,on?9:4,on?6:16,on?6:16,c.page);}
    else{rect(el,"复选框",3,3,18,18,on?c.solid:c.page,4,on?null:c.line);if(on)icon(el,"check",5,5,14,c.white,2.6);}
  }
  function segments(p,c,names,selected,x,y,w,actions,h=31) {
    rect(p,"分段控件",x,y,w,h,c.tint,7,c.line);
    const cell=(w-4)/names.length;
    names.forEach((name,i)=>{
      const b=frame(p,name,x+2+i*cell,y+2,cell,h-4,null,actions[i]);
      if(i===selected)rect(b,"选中",0,0,cell,h-4,c.page,5,c.line);
      text(b,name,1,0,cell-2,h-4,13,i===selected?600:450,i===selected?c.ink:c.sub,"center");
    });
  }
  function section(p,c,title,x,y,w,meta="") {
    text(p,title,x,y,w*.64,26,17,650,c.ink);
    if(meta)text(p,meta,x+w*.55,y,w*.45,26,12,450,c.sub,"right");
  }
  function notice(p,c,x,y,w,title,sub,tone="blue",action=null,label=null) {
    const colors={blue:[c.selected,c.blue,"info"],good:[c.mint,c.good,"check"],warn:[c.sand,c.warn,"attention"]};
    const [bg,fg,glyph]=colors[tone];const b=frame(p,title,x,y,w,62,bg);
    rect(b,"状态边线",0,0,3,62,fg,1);icon(b,glyph==="info"?"layers":glyph,14,13,18,fg);
    const available=w-(label?160:56);text(b,title,42,8,available,22,14,650,c.ink);text(b,sub,42,33,available,19,12,450,c.sub);
    if(label)button(b,c,label,w-112,15,96,action,"normal");
  }
  const catalog=[
    ["tdd","测试驱动开发","test","teal"],["grill-me","设计前的追问","inspect","violet"],
    ["api-contract","接口契约检查","code","blue"],["commit-guide","提交说明","branch","gold"],
    ["a11y-check","无障碍检查","inspect","green"],["design-review","设计走查","compare","red"],
    ["doc-lens","文档阅读","book","gray"],["release-notes","发行说明","notes","violet"]
  ];
  const storeItems=[["patch-review","补丁审查","compare","teal"],["trace-notes","调试笔记","notes","violet"]];
  const byId=id=>[...catalog,...storeItems].find(item=>item[0]===id)||catalog[0];
  const targets=[
    {name:"Claude Code",path:"~/.claude/skills",also:"OpenCode 也读取此目录",key:"claude"},
    {name:"Codex",path:"~/.agents/skills",also:"Cline、OpenCode、Pi 也读取此目录",key:"codex"},
    {name:"Cursor",path:"~/.cursor/skills",also:"独立入口",key:"cursor"}
  ];
  const screens=[
    ["library","本机资料库","同名 Skill 与真实入口"],["sources","同内容的多个来源","CC Switch 与 Magpie"],
    ["agent","按 Agent 补装","Claude Code 的待分配列表"],["matrix","分配对照","两个 Skill 与三个物理目标"],
    ["batch","批量分配预览","确认实际写入数量"],["result","逐目标结果","保留同内容与冲突项"],
    ["market","Skill 商城","目录浏览与一键安装"],["product","商城详情","来源、固定版本与默认目标"],
    ["setup","首次安装","选择目标和安装方式"],["installed","商城安装回读","确认本体与使用位置"],
    ["conflict","安装遇到同名冲突","只补装空闲目标"],["repair","需要处理","断链、失效记录与暂不可读"],
    ["paused","暂停与恢复","条目移出筛选后的结果"],["material","转为实体副本","只替换选中入口"],
    ["remove","从库中移除","区分解除链接、保留副本与回收本体"],["version","版本比较与回退","共享链接和独立副本的影响"],
    ["evaluation","评估结果","检查覆盖不完整"],["compact","紧凑深色窗口","1040 × 700 下保留阅读位置"],
    ["repo","仓库内安装","复用相同的本体与目标检查"],["import","从外部库入库","选择具体本体并保留来源"],
    ["uninstall","只卸载一个入口","最后一个链接与仍可用的副本"],["files","文件阅读","直接打开 SKILL.md"],
    ["rollback","没有可回退版本","解释条件并保留返回入口"],["quick","已有默认目标","第二个 Skill 直接安装"],
    ["retry","取消与重试","只重新预检待写入的目录"],["managed","受管 Skill 的使用位置","逐目录操作和移除本体"],
    ["overview","阅读说明","资料库的默认阅读入口"],["scan","本机扫描范围","Agent、外部库与未完整扫描目录"],
    ["compactReport","窄窗评估面板","1040 × 700 下完整呈现结果和操作栏"]
  ];
  const esc=value=>String(value).replace(/[&<>"']/g,char=>({"&":"&amp;","<":"&lt;",">":"&gt;","\"":"&quot;","'":"&#39;"}[char]));
  /** 每个按钮从底色到文字都是同一键盘热区，导出画板时仍保留各层。 */
  function svg(node) {
    const {type,x,y,width:w,height:h}=node;const e=esc;
    if(type==="frame"){
      const action=node.action?` data-action="${e(node.action)}" tabindex="0" role="button" aria-label="${e(node.name)}"`:"";
      const plate=node.fill||node.action?`<rect width="${w}" height="${h}" fill="${node.fill||"transparent"}"/>`:"";
      return `<g transform="translate(${x} ${y})" data-layer="${e(node.name)}"${action}>${plate}${node.children.map(svg).join("")}${node.action?`<rect class="focus" x="1.5" y="1.5" width="${w-3}" height="${h-3}" rx="6"/>`:""}</g>`;
    }
    if(type==="rectangle")return `<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="${node.cornerRadius}" fill="${node.fill}" ${node.stroke?`stroke="${node.stroke}" stroke-width="1"`:""}/>`;
    if(type==="ellipse")return `<ellipse cx="${x+w/2}" cy="${y+h/2}" rx="${w/2}" ry="${h/2}" fill="${node.fill}"/>`;
    if(type==="path")return `<svg x="${x}" y="${y}" width="${w}" height="${h}" viewBox="${node.viewBox.join(" ")}"><path d="${e(node.geometry)}" fill="none" stroke="${node.stroke}" stroke-width="${node.strokeWidth}" stroke-linecap="round" stroke-linejoin="round"/></svg>`;
    if(type==="text"){
      const tx=x+(node.align==="center"?w/2:node.align==="right"?w:0),anchor=node.align==="center"?"middle":node.align==="right"?"end":"start";
      return `<text x="${tx}" y="${y+h/2+node.size*.34}" fill="${node.color}" text-anchor="${anchor}" font-family="${node.mono?"Menlo, monospace":"-apple-system, BlinkMacSystemFont, 'PingFang SC', sans-serif"}" font-size="${node.size}" font-weight="${node.weight}" data-width="${w}">${e(node.content)}</text>`;
    }
    throw Error("不支持的图层 "+type);
  }
  return {light,dark,node,frame,rect,oval,text,icon,button,tool,pill,mark,rule,check,segments,section,notice,catalog,byId,targets,screens,svg,esc};
})();
if(typeof module!=="undefined")module.exports=SkillUI;
