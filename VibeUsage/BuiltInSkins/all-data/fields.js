// Every field of data interface v1 (docs/SKIN_DATA_INTERFACE.zh-CN.md),
// read by name, in the order the document lists them. Returns
// [path, value] rows; the path is the accessor under `vibeUsage`.
// An empty list is one row with `[]`, a null object one row with `null`.
function allDataRows(api) {
  const rows = [];
  const put = (path, value) => { rows.push([path, value]); };
  const list = (path, items, each) => {
    if (items.length === 0) put(path, []);
    items.forEach((item, index) => each(path + '[' + index + ']', item));
  };
  const strings = (path, items) => list(path, items, put);

  const period = (path, value) => {
    if (value === null) return put(path, null);
    put(path + '.id', value.id);
    put(path + '.start', value.start);
    put(path + '.end', value.end);
    put(path + '.granularity', value.granularity);
  };
  const amount = (path, value) => {
    put(path + '.costUsd', value.costUsd);
    put(path + '.tokens', value.tokens);
    put(path + '.input', value.input);
    put(path + '.output', value.output);
    put(path + '.cached', value.cached);
  };
  const options = (path, items) => list(path, items, (at, option) => {
    put(at + '.id', option.id);
    put(at + '.name', option.name);
  });
  const ranking = (path, items) => list(path, items, (at, row) => {
    put(at + '.id', row.id);
    put(at + '.name', row.name);
    put(at + '.costUsd', row.costUsd);
    put(at + '.tokens', row.tokens);
    put(at + '.costShare', row.costShare);
    put(at + '.tokenShare', row.tokenShare);
  });
  const meters = (path, items) => list(path, items, (at, meter) => {
    put(at + '.id', meter.id);
    put(at + '.label', meter.label);
    put(at + '.utilization', meter.utilization);
    put(at + '.resetsAt', meter.resetsAt);
    put(at + '.windowSeconds', meter.windowSeconds);
    put(at + '.expectedUtilization', meter.expectedUtilization);
    list(at + '.breakdown', meter.breakdown, (part, item) => {
      put(part + '.label', item.label);
      put(part + '.utilization', item.utilization);
    });
  });

  put('interfaceVersion', api.interfaceVersion);
  strings('capabilities', api.capabilities);
  const data = api.data;

  const meta = data.meta;
  put('data.meta.generatedAt', meta.generatedAt);
  put('data.meta.timezone', meta.timezone);
  put('data.meta.appearance', meta.appearance);
  put('data.meta.quotaDisplayMode', meta.quotaDisplayMode);
  put('data.meta.cnyPerUsd', meta.cnyPerUsd);
  put('data.meta.appVersion', meta.appVersion);

  put('data.app.updateAvailable', data.app.updateAvailable);
  put('data.app.updateVersion', data.app.updateVersion);
  put('data.account.linked', data.account.linked);
  put('data.sync.state', data.sync.state);
  put('data.sync.lastSuccessAt', data.sync.lastSuccessAt);

  const usage = data.usage;
  period('data.usage.period', usage.period);
  strings('data.usage.filters.tools', usage.filters.tools);
  strings('data.usage.filters.models', usage.filters.models);
  strings('data.usage.filters.terminals', usage.filters.terminals);
  options('data.usage.options.tools', usage.options.tools);
  options('data.usage.options.models', usage.options.models);
  options('data.usage.options.terminals', usage.options.terminals);
  put('data.usage.loading', usage.loading);
  put('data.usage.figures', usage.figures);
  period('data.usage.figuresPeriod', usage.figuresPeriod);
  put('data.usage.error', usage.error);
  if (usage.total === null) put('data.usage.total', null);
  else amount('data.usage.total', usage.total);
  list('data.usage.series', usage.series, (at, point) => {
    put(at + '.start', point.start);
    put(at + '.end', point.end);
    amount(at, point);
  });
  ranking('data.usage.rankings.tool', usage.rankings.tool);
  ranking('data.usage.rankings.model', usage.rankings.model);
  ranking('data.usage.rankings.terminal', usage.rankings.terminal);
  ranking('data.usage.rankings.project', usage.rankings.project);

  const activity = data.activity;
  put('data.activity.loading', activity.loading);
  put('data.activity.available', activity.available);
  put('data.activity.activeSeconds', activity.activeSeconds);
  put('data.activity.workSeconds', activity.workSeconds);
  put('data.activity.parallel', activity.parallel);
  put('data.activity.since', activity.since);
  list('data.activity.series', activity.series, (at, point) => {
    put(at + '.start', point.start);
    put(at + '.end', point.end);
    put(at + '.activeSeconds', point.activeSeconds);
    put(at + '.workSeconds', point.workSeconds);
  });

  list('data.quota', data.quota, (at, quota) => {
    put(at + '.provider', quota.provider);
    put(at + '.name', quota.name);
    put(at + '.plan', quota.plan);
    put(at + '.read.state', quota.read.state);
    put(at + '.read.reason', quota.read.reason);
    put(at + '.read.refreshing', quota.read.refreshing);
    put(at + '.read.source', quota.read.source);
    put(at + '.read.fetchedAt', quota.read.fetchedAt);
    put(at + '.read.dataAsOf', quota.read.dataAsOf);
    put(at + '.alert.tone', quota.alert.tone);
    put(at + '.alert.comment', quota.alert.comment);
    put(at + '.tightestMeterId', quota.tightestMeterId);
    meters(at + '.meters', quota.meters);
    meters(at + '.modelMeters', quota.modelMeters);
    const extra = quota.extraUsage;
    if (extra === null) return put(at + '.extraUsage', null);
    put(at + '.extraUsage.enabled', extra.enabled);
    put(at + '.extraUsage.spend', extra.spend);
    put(at + '.extraUsage.limit', extra.limit);
    put(at + '.extraUsage.utilization', extra.utilization);
  });
  return rows;
}
