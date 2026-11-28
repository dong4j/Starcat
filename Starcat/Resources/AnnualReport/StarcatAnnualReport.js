/* Swift owns the facts and locale strings. Only the selected chapter has live controls. */
(() => {
  'use strict';
  const chapters = ['intro', 'footprint', 'interests', 'journey', 'knowledge', 'reading', 'cover'];
  const countKeys = ['starActions', 'distinctStarredRepos', 'reposWithWriting'];
  const byId = id => document.getElementById(id);
  let report, labels, locale, step = 0;

  function post(action, id) {
    const message = {session: window.annualSession, action};
    if (id !== undefined) message.id = id;
    window.webkit.messageHandlers.annualReport.postMessage(message);
  }
  function node(tag, text, style) {
    const result = document.createElement(tag);
    if (text !== undefined) result.textContent = text;
    if (style) result.className = style;
    return result;
  }
  function button(title, action, style) {
    const result = node('button', title, style);
    result.type = 'button'; result.onclick = action;
    return result;
  }
  function number(value) { return value == null ? '—' : value.toLocaleString(locale); }
  function date(value, options = {dateStyle: 'medium'}) {
    return new Intl.DateTimeFormat(locale, {...options, timeZone: report.zone}).format(new Date(value));
  }
  function metric(key, value) {
    const box = node('div', undefined, 'metric');
    box.append(node('small', labels[key]), node('strong', number(value)));
    return box;
  }
  function grid(items) {
    const result = node('div', undefined, 'grid');
    result.append(...items);
    return result;
  }
  function row(label, value) {
    const result = node('div', undefined, 'row');
    result.append(node('dt', label), node('dd', value));
    return result;
  }
  function coverage(container) {
    container.append(node('p', `${labels.starActions} · ${labels[report.counts.starCoverage]}　/　${labels.knowledge} · ${labels[report.counts.localCoverage]}`, 'meta'));
  }
  function evidence(title, ids) {
    const items = byId('detail-items');
    byId('detail-title').textContent = title;
    items.replaceChildren();
    for (const id of ids) {
      const name = report.repositories[id];
      const item = name ? button(name, () => post('repository', id), 'repo') : node('p', `#${id}`);
      items.append(item);
    }
    if (!ids.length) items.append(node('p', labels.empty));
    byId('detail').showModal();
  }
  function groups(container, items, denominator) {
    if (!items.length) { container.append(node('p', labels.empty)); return; }
    const list = node('div', undefined, 'groups');
    for (const [index, group] of items.entries()) {
      const label = group.name ?? labels.unclassified;
      const line = button('', () => evidence(label, group.repositories), 'group');
      const track = node('i', undefined, 'track'), fill = node('i');
      fill.style.width = `${100 * group.repositories.length / Math.max(denominator || 0, 1)}%`;
      track.append(fill); track.setAttribute('aria-hidden','true');
      line.append(node('span',label),track,node('b',number(group.repositories.length)));
      if (index < 8) list.append(line);
      else {
        let more = list.querySelector('details');
        if (!more) { more = node('details'); more.append(node('summary',labels.all)); list.append(more); }
        more.append(line);
      }
    }
    container.append(list);
  }
  function intro(section) {
    section.className = 'hero';
    const art = node('div', undefined, 'orbit');
    art.setAttribute('aria-hidden','true'); art.append(node('i'),node('i'),node('i'),node('b','✦'));
    section.append(art,node('div',String(report.year),'year'),node('h1',labels.title),
      node('p',`${labels.through} ${date(report.through)} · ${report.zone}`),
      grid(countKeys.map(key => metric(key, report.counts[key]))),button(labels.begin,() => go(1),'primary'));
    coverage(section);
  }
  function footprint(section) {
    if (report.githubFailure) {
      section.append(node('p',`GitHub · ${labels[report.githubFailure === 'accessDenied' ? 'denied' : report.githubFailure]}`));
      return;
    }
    section.append(grid([metric('contributions',report.contributions),metric('restricted',report.restricted)]));
    const panel = node('div',undefined,'panel'), clip = node('div',undefined,'chart-scroll'), heat = node('div',undefined,'heat');
    const status = node('output',labels.githubDates,'meta');
    status.setAttribute('aria-live','polite'); heat.setAttribute('role','group'); heat.setAttribute('aria-label',labels.githubDates);
    const cells = [];
    for (const [index, day] of report.days.entries()) {
      const caption = `${day.date} · ${day.count == null ? labels.unknown : number(day.count)}`;
      const cell = button('', () => { status.textContent = caption; }, day.count == null ? 'cell unknown' : 'cell');
      cell.setAttribute('aria-label',caption); cell.title = caption; cell.tabIndex = index === 0 ? 0 : -1;
      if (day.level != null) cell.dataset.level = String(day.level);
      cell.style.gridRow = String(day.weekday + 1);
      cell.onfocus = () => { status.textContent = caption; };
      cell.onkeydown = event => {
        const move = {ArrowRight:7,ArrowLeft:-7,ArrowDown:1,ArrowUp:-1}[event.key];
        if (!move) return;
        event.preventDefault(); event.stopPropagation();
        const next = cells[Math.max(0,Math.min(cells.length-1,index+move))];
        cell.tabIndex = -1; next.tabIndex = 0; next.focus();
      };
      heat.append(cell); cells.push(cell);
    }
    clip.append(heat); panel.append(clip,status,node('p',`GitHub · ${labels[report.githubCoverage]}`,'meta')); section.append(panel);
    const stats = node('dl');
    for (const [key,value] of Object.entries(report.activity)) stats.append(row(labels[key],number(value)));
    section.append(stats);
  }
  function interests(section) {
    section.append(node('p',`${labels.classified} ${date(report.classified)}`));
    for (const [key,items] of [['topics',report.topics],['language',report.languages]]) {
      section.append(node('h2',labels[key])); groups(section,items,report.counts.distinctStarredRepos);
    }
    section.append(node('h2',labels.quarter));
    for (const period of report.quarters) {
      const detail = node('details');
      detail.append(node('summary',`${date(period.start,{month:'short'})} – ${date(period.through,{month:'short'})} · ${number(period.counts.distinctStarredRepos)}`));
      groups(detail,period.topics,period.counts.distinctStarredRepos); section.append(detail);
    }
  }
  function recorded(ids) { return ids.length || (report.counts.localCoverage === 'complete' ? 0 : null); }
  function journey(section) {
    section.append(grid([metric('distinctStarredRepos',report.counts.distinctStarredRepos),
      metric('added',recorded(report.library)),metric('used',recorded(report.using))]));
    if (!report.trails.length) section.append(node('p',labels.empty));
    for (const [index,trail] of report.trails.entries()) {
      const detail = node('details',undefined,'panel'); detail.open = index === 0;
      const title = report.repositories[trail.repository] || `#${trail.repository}`;
      detail.append(node('summary',title));
      const list = node('ol',undefined,'timeline');
      for (const event of trail.steps) {
        const line = node('li');
        line.append(node('strong',labels[event.action]),node('div',`${date(event.date)} · ${labels[event.source]}`,'meta'));
        list.append(line);
      }
      detail.append(list);
      if (report.repositories[trail.repository]) detail.append(button(title,() => post('repository',trail.repository)));
      section.append(detail);
    }
  }
  function knowledge(section) {
    section.append(grid([metric('reposWithWriting',report.counts.reposWithWriting),metric('added',recorded(report.library))]),
      node('p',`${labels.collectionStart} ${date(report.collectionStart)}`,'meta'));
    if (report.writing.length) section.append(button(labels.evidence,() => evidence(labels.reposWithWriting,report.writing)));
    const periods = node('dl');
    for (const period of report.months) periods.append(row(date(period.start,{month:'long'}),`${number(period.counts.reposWithWriting)} · ${labels[period.counts.localCoverage]}`));
    section.append(periods);
  }
  function reading(section) {
    const facts = {...report.counts, contributions: report.contributions};
    const panel = node('div',undefined,'panel');
    const sentence = (key, values) => {
      if (values.every(value => value != null)) {
        panel.append(node('p',labels[key].replace(/%(\d+)\$@/g,(_,position) => number(values[Number(position)-1]))));
      }
    };
    sentence('recordedContributions',[facts.contributions]);
    sentence('recordedStars',[facts.starActions,facts.distinctStarredRepos]);
    sentence('recordedWriting',[facts.reposWithWriting]);
    coverage(panel); section.append(panel);
    if (report.interpretation?.locale === locale) {
      for (const item of report.interpretation.observations) {
        section.append(node('p',item.text),node('div',item.evidence.map(key => `${labels[key]} ${number(facts[key])}`).join(' · '),'meta'));
      }
    }
    section.append(node('p',labels.consent));
    const generate = button(labels.interpret,() => post('interpret'),'primary');
    generate.disabled = ![...countKeys,'contributions'].some(key => facts[key] != null);
    section.append(generate);
  }
  function cover(section) {
    const card = node('div',undefined,'hero');
    card.append(node('div','GITHUB × STARCAT','folio'),node('div',String(report.year),'year'),
      grid(countKeys.filter(key => report.counts[key] != null).map(key => metric(key,report.counts[key]))));
    section.append(card,node('p',labels.disclosure),button(labels.publicPreview,() => post('share'),'primary'));
  }
  const draw = [intro,footprint,interests,journey,knowledge,reading,cover];
  function show() {
    const nav = byId('nav'); nav.replaceChildren(); nav.setAttribute('aria-label',labels.title);
    chapters.forEach((key,index) => {
      const item = button('',() => go(index));
      item.append(node('span',String(index+1).padStart(2,'0')),document.createTextNode(labels[key]));
      if (index === step) item.setAttribute('aria-current','step'); nav.append(item);
    });
    const section = node('section');
    section.append(node('div',`STARCAT / WRAPPED　${String(step+1).padStart(2,'0')} / 07`,'folio'));
    if (step) section.append(node('h1',labels[chapters[step]]));
    draw[step](section); byId('chapter').replaceChildren(section);
    byId('previous').textContent = '← ' + labels.previous; byId('previous').disabled = step === 0;
    byId('next').textContent = step === 6 ? labels.intro + ' ↺' : labels.next + ' →';
    byId('page').textContent = `${step+1} / 7 · ${labels[chapters[step]]}`;
    byId('progress').style.width = `${(step+1)/7*100}%`; byId('close').textContent = labels.close;
  }
  function go(index) {
    step = index; show(); window.scrollTo(0,0); byId('chapter').focus({preventScroll:true});
  }
  byId('previous').onclick = () => go(Math.max(0,step-1));
  byId('next').onclick = () => go((step+1)%7);
  byId('close').onclick = () => byId('detail').close();
  document.addEventListener('keydown',event => {
    if (!report || byId('detail').open || event.defaultPrevented || event.metaKey || event.altKey || event.ctrlKey) return;
    if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
      event.preventDefault(); go(Math.max(0,Math.min(6,step+(event.key === 'ArrowRight' ? 1 : -1))));
    }
  });
  window.renderAnnual = (data,strings,language,dark,reduce,scale) => {
    report = data; labels = strings; locale = language.replaceAll('_','-');
    const root = document.documentElement;
    root.lang = locale; root.classList.toggle('dark',dark); root.classList.toggle('reduce',reduce);
    root.style.setProperty('--scale',String(scale)); document.title = labels.title;
    show(); requestAnimationFrame(() => post('painted'));
  };
  post('ready');
})();
