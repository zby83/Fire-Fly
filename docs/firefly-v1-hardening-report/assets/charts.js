(function () {
  var style = getComputedStyle(document.documentElement);
  var accent = style.getPropertyValue('--accent').trim();
  var accent2 = style.getPropertyValue('--accent2').trim();
  var ink = style.getPropertyValue('--ink').trim();
  var muted = style.getPropertyValue('--muted').trim();
  var rule = style.getPropertyValue('--rule').trim();
  var bg2 = style.getPropertyValue('--bg2').trim();

  var el = document.getElementById('chart-suites');
  if (!el) return;

  var chart = echarts.init(el, null, { renderer: 'svg' });

  var suites = ['01 路由', '02 管线', '03 应用', '04 JSON-RPC', '05 SSE', '06 MCP', '07 访问日志'];
  var values = [9, 6, 12, 13, 6, 19, 3];

  chart.setOption({
    animation: false,
    grid: { left: 118, right: 56, top: 16, bottom: 40 },
    tooltip: {
      appendToBody: true,
      trigger: 'axis',
      axisPointer: { type: 'shadow' },
      formatter: function (params) {
        return params[0].name + '：' + params[0].value + ' 个子测试';
      }
    },
    xAxis: {
      type: 'value',
      max: 20,
      splitLine: { lineStyle: { color: rule } },
      axisLine: { show: false },
      axisTick: { show: false },
      axisLabel: { color: muted, fontSize: 11 }
    },
    yAxis: {
      type: 'category',
      inverse: true,
      data: suites,
      axisLine: { show: false },
      axisTick: { show: false },
      axisLabel: { color: ink, fontSize: 12 }
    },
    series: [{
      type: 'bar',
      data: values.map(function (v, i) {
        return {
          value: v,
          itemStyle: {
            color: i === 5 ? accent2 : accent,
            borderRadius: [0, 3, 3, 0]
          }
        };
      }),
      barWidth: 18,
      label: {
        show: true,
        position: 'right',
        color: muted,
        fontFamily: 'JetBrainsMono',
        fontSize: 11
      }
    }]
  });

  window.addEventListener('resize', function () { chart.resize(); });
})();
