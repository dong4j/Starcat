/* 独立评审场景可从目录直达，也可承接前一项操作的结果。所有安装与恢复只改变浏览器内的演示状态。 */
const SkillReviewScenarios=(()=>{
  const node=typeof require==="function";
  const u=node?require("./界面.js"):SkillUI,w=node?require("./工作台.js"):SkillWorkspaceBoards;
  const market=node?require("./商城.js"):SkillMarketBoards,ops=node?require("./操作.js"):SkillOperationBoards,details=node?require("./详情.js"):SkillInspectBoards;
  const entries=[["guide","新版导览｜本机管理与商城","评审路径与尺寸"],...u.screens];
  function defaults(id) {
    const state={product:"patch-review",mode:"link",targets:[true,true,false],remember:true,agent:"Claude Code",agentTab:1,source:1};
    if(id==="quick")Object.assign(state,{hasDefaults:true,product:"trace-notes"});
    if(id==="conflict"||id==="repo")state.targets=[true,true,true];
    if(id==="paused")state.paused=true;
    if(["remove","uninstall"].includes(id))state.materialized=true;
    return state;
  }
  function artboard(id,state=defaults(id)) {
    if(id==="guide")return w.guide();
    if(["library","sources","compact","files"].includes(id))return w.library(id,state);
    if(id==="overview")return details.overview(state);
    if(id==="scan")return details.scan();
    if(id==="compactReport")return details.compactReport(state);
    if(id==="agent")return w.agent(id,state);
    if(id==="managed")return details.managed(state);
    if(id==="matrix")return ops.matrix(state);
    if(["batch","result","retry"].includes(id))return ops.batch(id,state);
    if(id==="market")return market.market();
    if(["product","quick"].includes(id))return market.product(id,state);
    if(id==="setup")return market.setup(state);
    if(id==="installed")return market.installed(state);
    if(id==="conflict"||id==="repo")return market.conflict(id==="repo",state);
    if(id==="repair")return ops.repair(state);
    if(id==="paused")return ops.paused(state);
    if(["material","uninstall","remove","import"].includes(id))return ops.plan(id,state);
    if(id==="version"||id==="rollback")return details.version(id,state);
    if(id==="evaluation")return details.evaluation(state);
    throw Error("未知画板 "+id);
  }
  return {entries,artboard,defaults};
})();
if(typeof module!=="undefined")module.exports=SkillReviewScenarios;
