(() => {
  'use strict';
  const width = 1190, height = 1684;
  const clean = value => String(value ?? '').replace(/[\p{Cc}\u202A-\u202E\u2066-\u2069]/gu, ' ').replace(/\s+/gu, ' ').trim();
  const direction = text => {
    const first = text.match(/\p{L}/u)?.[0] ?? '';
    return /[\p{Script=Arabic}\p{Script=Hebrew}]/u.test(first) ? 'rtl' : 'ltr';
  };
  function pdf(name, role, rows, language) {
    const canvas = document.createElement('canvas');
    canvas.width = width; canvas.height = height;
    const ctx = canvas.getContext('2d', {alpha:false});
    if (!ctx) throw Error('PDF rendering is unavailable.');
    const pages = [];
    const margin = 76;
    let y;
    function line(text, offset, ypos, color = '#22384a') {
      ctx.direction = direction(text);
      ctx.textAlign = "left";
      ctx.fillStyle = color;
      ctx.fillText(text, margin + offset, ypos);
    }
    function start() {
      ctx.fillStyle = '#fff'; ctx.fillRect(0,0,width,height);
      ctx.font = 'bold 39px Arial, sans-serif';
      line(language==='ar'?'صلاحيات المستخدم':'User permissions',0,108,'#14394d');
      ctx.fillStyle = '#167187'; ctx.fillRect(margin,133,width-2*margin,4);
      y = 195;
    }
    function finish() {
      ctx.font = '23px Arial, sans-serif';
      line(`Page ${pages.length+1}`,0,height-66,'#506473');
      pages.push(atob(canvas.toDataURL('image/jpeg',.88).split(',')[1]));
    }
    function wrap(text, indent, font, color) {
      ctx.font = font;
      function emit(value) {
        if (y > height-137) { finish(); start(); ctx.font=font; }
        line(value,indent,y,color); y += 47;
      }
      const max = width-2*margin-indent;
      let row = '';
      const add = word => {
        const candidate = row ? row+' '+word : word;
        if (ctx.measureText(candidate).width <= max) { row=candidate; return; }
        if (row) { emit(row); row=''; }
        for (const ch of word) {
          if (row && ctx.measureText(row+ch).width>max) { emit(row); row=''; }
          row+=ch;
        }
      };
      for (const word of text.split(' ')) add(word);
      if (row) emit(row);
    }
    start();
    if (name) wrap(name,0,'bold 34px Arial, sans-serif','#14394d');
    if (role) wrap(role,0,'28px Arial, sans-serif','#506473');
    y+=27;
    if (!rows.length) wrap(language==='ar'?'لا توجد صلاحيات محفوظة.':'No saved permissions in the assignment tree.',0,'28px Arial, sans-serif');
    for (const row of rows) {
      const level = Number.isInteger(row.level) ? Math.max(0,Math.min(4,row.level)) : 0;
      wrap(row.label,level*44,(level<2?'bold ':'')+'29px Arial, sans-serif');
    }
    finish();
    const objects = ['<< /Type /Catalog /Pages 2 0 R >>',
      `<< /Type /Pages /Count ${pages.length} /Kids [${pages.map((_,i)=>`${3+i*3} 0 R`).join(' ')}] >>`];
    for (const [i,jpeg] of pages.entries()) {
      const id = 3+i*3, content = 'q 595 0 0 842 0 0 cm /Im Do Q';
      objects.push(`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /XObject << /Im ${id+1} 0 R >> >> /Contents ${id+2} 0 R >>`,
        `<< /Type /XObject /Subtype /Image /Width ${width} /Height ${height} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpeg.length} >>\nstream\n${jpeg}\nendstream`,
        `<< /Length ${content.length} >>\nstream\n${content}\nendstream`);
    }
    let data='%PDF-1.4\n%\xff\xff\xff\xff\n';
    const offsets=objects.map((body,i)=>{const offset=data.length;data+=`${i+1} 0 obj\n${body}\nendobj\n`;return offset;});
    const xref=data.length;
    data+=`xref\n0 ${objects.length+1}\n0000000000 65535 f \n`+offsets.map(n=>String(n).padStart(10,'0')+' 00000 n \n').join('');
    return new Blob([Uint8Array.from(data,c=>c.charCodeAt(0)),
      `trailer\n<< /Size ${objects.length+1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`], {type:'application/pdf'});
  }
  window.openPrasPermissionsPdf = ({name, workspaceRole, rows, existingViewer, language='en'} = {}) => {
    const viewer = existingViewer || window.open('about:blank','_blank');
    if (!viewer) throw Error('Allow pop-ups to open the permissions PDF.');
    let url;
    try {
      viewer.opener = null;
      const labels = Array.isArray(rows) ? rows.map(row=>({level:row?.level,label:clean(row?.label)})).filter(row=>row.label) : [];
      url=URL.createObjectURL(pdf(clean(name),clean(workspaceRole),labels,language));
      viewer.location.replace(url);
      const timer=setInterval(()=>{
        if (!viewer.closed) return;
        clearInterval(timer); URL.revokeObjectURL(url);
      },5000);
    } catch (err) {
      if (url) URL.revokeObjectURL(url);
      viewer.close(); throw err;
    }
  };
})();
