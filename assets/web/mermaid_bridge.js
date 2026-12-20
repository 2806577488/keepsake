/*
 * Keepsake Mermaid 桥接脚本。
 *
 * 由离屏 WebView 加载：window.__keepsakeRender(id, code) 渲染完成后，把 SVG 字符串
 * 通过 JavaScriptChannel（KeepsakeMermaidBridge）回传给 Dart 侧，再用 flutter_svg 画。
 *
 * 全部用 ES5 写，避免老一点点的 WebView 内核不认新语法。
 */
(function () {
  // flutter_svg 不解析 mermaid 输出的 <style> 选择器，所以这里把最终计算样式内联到每个元素上。
  var STYLE_PROPS = [
    'fill',
    'fill-opacity',
    'fill-rule',
    'stroke',
    'stroke-width',
    'stroke-opacity',
    'stroke-dasharray',
    'stroke-linecap',
    'stroke-linejoin',
    'opacity',
    'font-family',
    'font-size',
    'font-weight',
    'font-style',
    'text-anchor',
    'dominant-baseline'
  ];

  function reply(id, payload) {
    try {
      if (window.KeepsakeMermaidBridge && window.KeepsakeMermaidBridge.postMessage) {
        window.KeepsakeMermaidBridge.postMessage(JSON.stringify(payload));
      }
    } catch (e) {
      // 通道不可用就算了，Dart 侧会超时回退成代码块。
    }
  }

  function fail(id, message) {
    reply(id, { id: id, error: String(message || 'mermaid 渲染失败') });
  }

  function styleMap(node) {
    var map = {};
    var raw = node.getAttribute('style') || '';
    var parts = raw.split(';');
    for (var i = 0; i < parts.length; i++) {
      var idx = parts[i].indexOf(':');
      if (idx > 0) {
        map[parts[i].slice(0, idx).trim()] = parts[i].slice(idx + 1).trim();
      }
    }
    return map;
  }

  function serializeStyle(map) {
    var out = '';
    for (var key in map) {
      if (Object.prototype.hasOwnProperty.call(map, key)) {
        out += key + ':' + map[key] + ';';
      }
    }
    return out;
  }

  function inlineStyles(svg) {
    var nodes = svg.querySelectorAll('*');
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (!node.tagName) continue;
      var tag = node.tagName.toLowerCase();
      if (tag === 'style' || tag === 'foreignobject') continue;
      var computed = window.getComputedStyle(node);
      var map = styleMap(node);
      for (var j = 0; j < STYLE_PROPS.length; j++) {
        var value = computed.getPropertyValue(STYLE_PROPS[j]);
        if (value) {
          map[STYLE_PROPS[j]] = value;
        }
      }
      node.setAttribute('style', serializeStyle(map));
    }
    // mermaid 默认带一段 <style>；选择器 flutter_svg 支持不全，去掉以免干扰。
    var styles = svg.querySelectorAll('style');
    for (var k = 0; k < styles.length; k++) {
      if (styles[k].parentNode) styles[k].parentNode.removeChild(styles[k]);
    }
    // htmlLabels 在 Dart 侧已经关掉，这里再兜底清一次 foreignObject（flutter_svg 不支持）。
    var foreign = svg.querySelectorAll('foreignObject');
    for (var n = 0; n < foreign.length; n++) {
      if (foreign[n].parentNode) foreign[n].parentNode.removeChild(foreign[n]);
    }
  }

  function svgSize(svg) {
    var viewBox = svg.getAttribute('viewBox');
    if (!viewBox) {
      var box = svg.getBBox();
      viewBox = box.x + ' ' + box.y + ' ' + box.width + ' ' + box.height;
      svg.setAttribute('viewBox', viewBox);
    }
    var parts = viewBox.split(/[\s,]+/).map(Number);
    var width = parts[2] > 0 ? parts[2] : 1;
    var height = parts[3] > 0 ? parts[3] : 1;
    return { width: width, height: height };
  }

  function parseMarkerRef(value) {
    if (!value) return null;
    var match = /url\(\s*['"]?#([^'")]+)/.exec(value);
    return match ? match[1] : null;
  }

  function markerTransform(el, marker, atStart) {
    if (!el.getTotalLength) return null;
    var length = el.getTotalLength();
    if (!(length > 0)) return null;
    var eps = Math.min(0.5, Math.max(length / 1000, 0.01));
    var a;
    var b;
    if (atStart) {
      a = el.getPointAtLength(0);
      b = el.getPointAtLength(eps);
    } else {
      a = el.getPointAtLength(length - eps);
      b = el.getPointAtLength(length);
    }
    var angle = (Math.atan2(b.y - a.y, b.x - a.x) * 180) / Math.PI;
    var point = atStart ? a : b;
    var refX = parseFloat(marker.getAttribute('refX') || '0') || 0;
    var refY = parseFloat(marker.getAttribute('refY') || '0') || 0;
    var markerWidth = parseFloat(marker.getAttribute('markerWidth') || '3') || 3;
    var markerHeight = parseFloat(marker.getAttribute('markerHeight') || '3') || 3;
    var sx = 1;
    var sy = 1;
    var viewBox = marker.getAttribute('viewBox');
    if (viewBox) {
      var parts = viewBox.split(/[\s,]+/).map(Number);
      if (parts[2] > 0) sx = markerWidth / parts[2];
      if (parts[3] > 0) sy = markerHeight / parts[3];
    }
    var units = marker.getAttribute('markerUnits') || 'strokeWidth';
    if (units !== 'userSpaceOnUse') {
      var strokeWidth = parseFloat(window.getComputedStyle(el).getPropertyValue('stroke-width')) || 1;
      sx *= strokeWidth;
      sy *= strokeWidth;
    }
    return (
      'translate(' + point.x + ',' + point.y + ') rotate(' + angle + ') scale(' + sx + ',' + sy + ')' +
      ' translate(' + -refX + ',' + -refY + ')'
    );
  }

  // flutter_svg 不认 <marker>，这里把箭头/圆点 marker 展开成普通 <g transform>，保证箭头还在。
  function flattenMarkers(svg) {
    var markerNodes = svg.querySelectorAll('marker');
    if (!markerNodes.length) return;
    var markers = {};
    for (var i = 0; i < markerNodes.length; i++) {
      markers[markerNodes[i].getAttribute('id')] = markerNodes[i];
    }
    var attrs = ['marker-start', 'marker-end', 'marker-mid'];
    var targets = svg.querySelectorAll('[marker-start],[marker-end],[marker-mid]');
    for (var t = 0; t < targets.length; t++) {
      var el = targets[t];
      for (var k = 0; k < attrs.length; k++) {
        var attr = attrs[k];
        var raw = el.getAttribute(attr);
        if (!raw) continue;
        var atStart = attr === 'marker-start';
        var id = attr === 'marker-mid' ? null : parseMarkerRef(raw);
        var marker = id ? markers[id] : null;
        try {
          if (marker) {
            var transform = markerTransform(el, marker, atStart);
            if (transform) {
              var group = document.createElementNS('http://www.w3.org/2000/svg', 'g');
              group.setAttribute('transform', transform);
              var markerStyle = marker.getAttribute('style');
              if (markerStyle) group.setAttribute('style', markerStyle);
              for (var c = 0; c < marker.children.length; c++) {
                group.appendChild(marker.children[c].cloneNode(true));
              }
              if (el.parentNode) el.parentNode.insertBefore(group, el.nextSibling);
            }
          }
        } catch (e) {
          // 单个箭头失败不影响整张图
        }
        el.removeAttribute(attr);
      }
    }
    for (var m = 0; m < markerNodes.length; m++) {
      if (markerNodes[m].parentNode) markerNodes[m].parentNode.removeChild(markerNodes[m]);
    }
  }

  function parseViewBox(svg) {
    var raw = svg.getAttribute('viewBox') || '';
    var parts = raw.split(/[\s,]+/).map(Number);
    if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
      return { x: parts[0], y: parts[1], width: parts[2], height: parts[3] };
    }
    return null;
  }

  function stripSimpleHtml(text) {
    return String(text || '').replace(
      /<\/?(?:b|strong|i|em|u|s|span|div|p|small|font|code)(?:\s[^>]*)?>/gi,
      ''
    );
  }

  function setStyleProp(node, prop, value) {
    if (node.style && node.style.setProperty) {
      node.style.setProperty(prop, value);
    }
  }

  /*
   * Mermaid 的 htmlLabels:false 不会对没有空格的中文长句自动换行（flutter_svg 又不支持
   * foreignObject，只能用 htmlLabels:false）。这里在交给 Mermaid 之前给引号里的长标签
   * 插入 <br/>，让 Mermaid 自己算出更窄、更适合手机的节点宽度和高度。
   * 只处理 flowchart 的标签；style/classDef/注释行跳过。
   */
  function wrapQuotedLine(content, maxUnits) {
    var text = String(content || '');
    if (!text) return text;
    var pieces = text.split(/<br\s*\/?>/i);
    var out = [];
    for (var p = 0; p < pieces.length; p++) {
      var piece = pieces[p];
      var buf = '';
      var units = 0;
      var i = 0;
      while (i < piece.length) {
        var ch = piece.charAt(i);
        if (ch === '<') {
          var close = piece.indexOf('>', i);
          if (close >= 0) {
            buf += piece.slice(i, close + 1);
            i = close + 1;
            continue;
          }
        }
        var code = piece.charCodeAt(i);
        var width = code > 0x2e7f ? 1 : 0.56;
        if (units + width > maxUnits && buf.replace(/\s/g, '') !== '') {
          // 英文尽量在空格/标点后断开；中文直接按字宽断行。
          var cut = buf.length - 1;
          if (code <= 0x7f) {
            var space = buf.lastIndexOf(' ');
            if (space > buf.length * 0.55) cut = space;
          }
          var head = buf.slice(0, cut + 1).replace(/\s+$/, '');
          var tail = buf.slice(cut + 1).replace(/^\s+/, '');
          out.push(head);
          buf = tail;
          units = 0;
          for (var k = 0; k < buf.length; k++) {
            units += buf.charCodeAt(k) > 0x2e7f ? 1 : 0.56;
          }
        }
        buf += ch;
        units += width;
        i += 1;
      }
      if (buf !== '') out.push(buf);
    }
    return out.join('<br/>');
  }

  function wrapFlowchartLabels(code) {
    if (!/^\s*(?:flowchart|graph)\b/im.test(code)) return code;
    var lines = String(code).split('\n');
    for (var i = 0; i < lines.length; i++) {
      var original = lines[i];
      if (/^\s*(%%|classDef\b|class\b|style\b|linkStyle\b|click\b|accTitle\b|accDescr\b)/.test(original)) {
        continue;
      }
      var replaced = original.replace(/"((?:\\.|[^"\\])*)"/g, function (whole, content) {
        if (!content) return whole;
        var wrapped = wrapQuotedLine(content, 18);
        return '"' + wrapped + '"';
      });
      lines[i] = replaced;
    }
    return lines.join('\n');
  }

  /*
   * 把 mermaid 默认的"流程图"整理成 ChatGPT 风格的卡片式排版：
   * - 圆角节点；柔和底色由 theme 负责，模型给的 classDef/style 仍生效；
   * - 同一 rank 只有一个节点时，把节点放宽到图中最大宽度，避免小方块挤在中间；
   * - 多行节点文案左对齐、首行加粗（Mermaid htmlLabels:false 下模型常写 <b> 标签）；
   * - 去掉字面 HTML 标签，兼容 `<br/>` 换行。
   * 只处理 flowchart；时序图/饼图等保持原样。
   */
  function beautifyFlowchart(svg) {
    var role = (svg.getAttribute('aria-roledescription') || '').toLowerCase();
    if (role.indexOf('flowchart') < 0) return;
    var viewBox = parseViewBox(svg);
    if (!viewBox) return;

    var tspans = svg.querySelectorAll('tspan');
    for (var i = 0; i < tspans.length; i++) {
      var span = tspans[i];
      var raw = span.textContent || '';
      if (raw.indexOf('<') >= 0) {
        var hadBold = /<\s*(b|strong)\b/i.test(raw);
        span.textContent = stripSimpleHtml(raw);
        if (hadBold) setStyleProp(span, 'font-weight', '600');
      }
    }

    var nodes = svg.querySelectorAll('g.node');
    var infos = [];
    var maxNatural = 0;
    for (var n = 0; n < nodes.length; n++) {
      var node = nodes[n];
      var rects = node.querySelectorAll('rect');
      var rect = null;
      for (var r = 0; r < rects.length; r++) {
        var rw = parseFloat(rects[r].getAttribute('width') || '0');
        var rh = parseFloat(rects[r].getAttribute('height') || '0');
        if (rw > 0 && rh > 0) {
          rect = rects[r];
          break;
        }
      }
      if (!rect) continue;
      var w = parseFloat(rect.getAttribute('width') || '0');
      var h = parseFloat(rect.getAttribute('height') || '0');
      if (!(w > 0) || !(h > 0)) continue;
      var radius = Math.min(12, h / 2);
      rect.setAttribute('rx', String(radius));
      rect.setAttribute('ry', String(radius));
      if (w > maxNatural) maxNatural = w;
      var matrix = null;
      try {
        matrix = node.transform.baseVal.consolidate();
      } catch (e) {}
      if (!matrix) continue;
      var fillRaw = '';
      try {
        fillRaw = window.getComputedStyle(rect).getPropertyValue('fill') || rect.getAttribute('fill') || '';
      } catch (e) {}
      var rgb = /rgba?\(\s*(\d+)[,\s]+(\d+)[,\s]+(\d+)/i.exec(fillRaw);
      var darkFill = false;
      if (rgb) {
        var lum = (0.299 * Number(rgb[1]) + 0.587 * Number(rgb[2]) + 0.114 * Number(rgb[3])) / 255;
        darkFill = lum < 0.55;
      }
      infos.push({
        node: node,
        rect: rect,
        cx: matrix.matrix.e,
        cy: matrix.matrix.f,
        w: w,
        h: h,
        dark: darkFill
      });
    }

    var desired = Math.min(maxNatural, viewBox.width - 32);
    for (var a = 0; a < infos.length; a++) {
      var info = infos[a];
      var multiRow = false;
      for (var b = 0; b < infos.length; b++) {
        if (a === b) continue;
        var other = infos[b];
        if (Math.abs(info.cy - other.cy) < (info.h + other.h) / 2 + 16) {
          multiRow = true;
          break;
        }
      }
      if (multiRow) continue;
      var room = 2 * Math.min(
        info.cx - (viewBox.x + 16),
        viewBox.x + viewBox.width - 16 - info.cx
      );
      var newW = Math.max(info.w, Math.min(desired, room));
      var oldX = parseFloat(info.rect.getAttribute('x') || String(-info.w / 2));
      info.rect.setAttribute('x', String(oldX + (info.w - newW) / 2));
      info.rect.setAttribute('width', String(newW));
      info.w = newW;
    }

    for (var t = 0; t < infos.length; t++) {
      var item = infos[t];
      var texts = item.node.querySelectorAll('text');
      for (var x = 0; x < texts.length; x++) {
        var text = texts[x];
        var rows = text.querySelectorAll('tspan');
        var fontSize = parseFloat(text.style.fontSize || '15') || 15;
        if (rows.length > 1) {
          // Mermaid 的 SVG 文本行距固定 1em，中文行会贴在一起。把后续行改成
          // 1.3em 行距，并只向下加高节点（不动 top / 连线入点；出线从旧底部
          // 到新底部的一段会被节点盖住，从新底边露出）。配合 rankSpacing 48，
          // 放大行距后仍留有适中的箭头间距。
          for (var d = 0; d < rows.length; d++) {
            rows[d].setAttribute('dy', d === 0 ? '1em' : (d === 1 ? '1.6em' : '1.3em'));
          }
          var extra = (rows.length - 1) * fontSize * 0.3 + fontSize * 0.3;
          var oldH = parseFloat(item.rect.getAttribute('height') || String(item.h));
          item.rect.setAttribute('height', String(oldH + extra));
          item.h += extra;
        }
        var nonEmpty = [];
        for (var y = 0; y < rows.length; y++) {
          if ((rows[y].textContent || '').replace(/\s/g, '') !== '') {
            nonEmpty.push(rows[y]);
          }
        }
        if (nonEmpty.length < 1) continue;
        setStyleProp(nonEmpty[0], 'font-weight', '600');
        if (nonEmpty.length < 2) continue;
        // 深色底节点（例如自定义的深蓝标题条/深绿输出条）保留居中排版；
        // 浅色卡片里的多行说明左对齐，读起来更像 ChatGPT 的说明卡。
        if (item.dark) {
          continue;
        }
        var rx = parseFloat(item.rect.getAttribute('x') || String(-item.w / 2));
        text.setAttribute('text-anchor', 'start');
        setStyleProp(text, 'text-anchor', 'start');
        for (var z = 0; z < rows.length; z++) {
          rows[z].setAttribute('x', String(rx + 18));
          setStyleProp(rows[z], 'text-anchor', 'start');
        }
      }
    }

    var clusters = svg.querySelectorAll('g.cluster rect');
    for (var c = 0; c < clusters.length; c++) {
      var cr = clusters[c];
      var ch = parseFloat(cr.getAttribute('height') || '0');
      if (ch > 0) {
        var crx = Math.min(12, ch / 2);
        cr.setAttribute('rx', String(crx));
        cr.setAttribute('ry', String(crx));
      }
    }
  }

  window.__keepsakeRender = function (id, code) {
    if (!window.mermaid) {
      fail(id, 'mermaid 未加载');
      return;
    }
    try {
      window.mermaid.initialize({
        startOnLoad: false,
        securityLevel: 'strict',
        // ChatGPT 风格的清爽配色：白底、浅灰柔和边框、深灰文字、细灰连线。
        // 模型自己的 style/classDef 仍会覆盖这里的默认色。
        theme: 'base',
        themeVariables: {
          darkMode: false,
          background: '#FFFFFF',
          primaryColor: '#FFFFFF',
          primaryTextColor: '#1F2328',
          primaryBorderColor: '#D0D7DE',
          mainBkg: '#FFFFFF',
          nodeBorder: '#D0D7DE',
          lineColor: '#9AA1AA',
          secondaryColor: '#F6F8FA',
          tertiaryColor: '#F6F8FA',
          clusterBkg: '#FFFFFF',
          clusterBorder: '#E6E8EB',
          edgeLabelBackground: '#FFFFFF',
          textColor: '#1F2328',
          titleColor: '#1F2328',
          labelBackground: '#FFFFFF',
          fontFamily: '"Noto Sans SC", "Noto Sans CJK SC", "PingFang SC", "Microsoft YaHei", "Segoe UI", Roboto, sans-serif',
          fontSize: '15px'
        },
        fontFamily: '"Noto Sans SC", "Noto Sans CJK SC", "PingFang SC", "Microsoft YaHei", "Segoe UI", Roboto, sans-serif',
        flowchart: {
          htmlLabels: false,
          useMaxWidth: false,
          curve: 'basis',
          nodeSpacing: 34,
          rankSpacing: 48,
          wrappingWidth: 280,
          padding: 16,
          diagramPadding: 16
        },
        diagramPadding: 16,
        sequence: { useMaxWidth: false },
        gantt: { useMaxWidth: false },
        class: { useMaxWidth: false },
        state: { useMaxWidth: false },
        er: { useMaxWidth: false },
        pie: { useMaxWidth: false },
        journey: { useMaxWidth: false },
        mindmap: { useMaxWidth: false },
        timeline: { useMaxWidth: false }
      });
      window.mermaid.render('keepsake-mermaid-' + id, wrapFlowchartLabels(code)).then(
        function (result) {
          // mermaid 需要元素在文档里才能算出 getBBox / computed style，挂到屏幕外量尺寸。
          var holder = document.createElement('div');
          holder.setAttribute('style', 'position:absolute;left:-100000px;top:0;');
          holder.innerHTML = result.svg;
          document.body.appendChild(holder);
          try {
            var svg = holder.querySelector('svg');
            if (!svg) {
              throw new Error('mermaid 没有输出 SVG');
            }
            inlineStyles(svg);
            flattenMarkers(svg);
            beautifyFlowchart(svg);
            var size = svgSize(svg);
            svg.setAttribute('width', String(size.width));
            svg.setAttribute('height', String(size.height));
            var out = new XMLSerializer().serializeToString(svg);
            reply(id, { id: id, svg: out });
          } catch (e) {
            fail(id, e && e.message ? e.message : e);
          } finally {
            if (holder.parentNode) holder.parentNode.removeChild(holder);
          }
        },
        function (err) {
          fail(id, err && err.message ? err.message : err);
        }
      );
    } catch (e) {
      fail(id, e && e.message ? e.message : e);
    }
  };
})();
