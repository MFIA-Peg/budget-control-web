window.createPrasPaymentProvenance = ({rpc,feedback}) => {
  const missing = 'Not recorded';
  function openPreview(mime, content, preview) {
    const url = URL.createObjectURL(new Blob([content], {type:mime}));
    preview.location.replace(url);
    setTimeout(() => URL.revokeObjectURL(url), 60000);
  }
  const binary = value => Uint8Array.from(value, char => char.charCodeAt(0));

  function reportPdf(record, provenance) {
    const original = provenance.original ?? {};
    const lines = [
      'Internal Payment Report', `Request: ${record.reference}`, `Beneficiary: ${record.beneficiary ?? missing}`,
      ...((record.department ?? original.department) ? [`Department: ${record.department ?? original.department}`] : []),
      ...((record.project ?? record.project_name ?? original.project) ? [`Project: ${record.project ?? record.project_name ?? original.project}`] : []),
      `Amount (SAR): ${record.amount_sar ?? missing}`, `Payment reference: ${record.payment_reference ?? missing}`,
      `Initiated by: ${original.initiator ?? missing}`, `Submitted: ${original.submitted_at ?? missing}`,
      'Recorded actions and approvals',
      ...provenance.events.map(event => `${event.recorded_at} | ${event.event.replaceAll('_',' ')} | ${event.actor ?? missing}`)
    ];
    if (!provenance.events.length) lines.push(missing);
    const canvas = document.createElement('canvas');
    canvas.width = 1190; canvas.height = 1684;
    const ctx = canvas.getContext('2d');
    if (!ctx) throw Error('PDF rendering is unavailable in this browser.');
    const images = [];
    let y;
    function startPage() {
      ctx.fillStyle = '#fff'; ctx.fillRect(0,0,canvas.width,canvas.height);
      ctx.fillStyle = '#183046'; ctx.font = '28px Arial, sans-serif'; y = 90;
    }
    function draw(line) {
      if (y > 1570) { images.push(atob(canvas.toDataURL('image/jpeg',0.92).split(',')[1])); startPage(); }
      ctx.fillText(line,68,y); y += 43;
    }
    startPage();
    for (const line of lines) {
      let part = '';
      for (const char of line) {
        if (ctx.measureText(part+char).width > canvas.width-136) { draw(part); part=''; }
        part+=char;
      }
      draw(part);
    }
    images.push(atob(canvas.toDataURL('image/jpeg',0.92).split(',')[1]));
    const objects = ['<< /Type /Catalog /Pages 2 0 R >>',
      `<< /Type /Pages /Count ${images.length} /Kids [${images.map((_,index)=>`${3+index*3} 0 R`).join(' ')}] >>`];
    for (const [index,jpg] of images.entries()) {
      const page=3+index*3;
      const stream='q 595 0 0 842 0 0 cm /ReportPage Do Q';
      objects.push(`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /XObject << /ReportPage ${page+1} 0 R >> >> /Contents ${page+2} 0 R >>`,
        `<< /Type /XObject /Subtype /Image /Width 1190 /Height 1684 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpg.length} >>\nstream\n${jpg}\nendstream`,
        `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`);
    }
    let pdf='%PDF-1.4\n';
    const offsets=objects.map((value,index)=>{const offset=pdf.length;pdf+=`${index+1} 0 obj\n${value}\nendobj\n`;return offset;});
    const xref=pdf.length;
    pdf+=`xref\n0 ${objects.length+1}\n0000000000 65535 f \n`+offsets.map(o=>String(o).padStart(10,'0')+' 00000 n \n').join('');
    return binary(pdf+`trailer\n<< /Size ${objects.length+1} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`);
  }

  function button(label, action) {
    const control=document.createElement('button');
    control.type='button'; control.textContent=label; control.onclick=action;
    return control;
  }
  async function inPreview(operation) {
    const preview=window.open('about:blank','_blank');
    if (!preview) throw Error('Allow pop-ups to open this document.');
    preview.opener=null;
    try { await operation(preview); } catch (err) { preview.close(); throw err; }
  }
  function controls(record,status) {
    const safe=fn=>async event=>{
      const current=event.currentTarget;current.disabled=true;
      try {await fn();} catch(error){feedback(status,error.message,true);} finally{current.disabled=false;}
    };
    const load=()=>rpc('payment_provenance',{p_draft:record.id});
    return [button('Original Request',safe(async()=>{
      const {original}=await load();
      const dialog=document.createElement('dialog');
      const title=document.createElement('h2');title.textContent='Original Request';dialog.setAttribute('aria-label',title.textContent);
      dialog.append(title);
      const fields=document.createElement('dl');fields.className='pras-request-summary';dialog.append(fields);
      for (const [label,value] of Object.entries({Request:original?.reference,Initiator:original?.initiator,Submitted:original?.submitted_at,
        Amount:original?.amount,Currency:original?.currency,Beneficiary:original?.beneficiary,Purpose:original?.purpose,
        ...(original?.department ? {Department:original.department} : {}),...(original?.project ? {Project:original.project} : {})})) {
        const term=document.createElement('dt'),description=document.createElement('dd');term.textContent=label;description.textContent=value??missing;
        fields.append(term,description);
      }
      for (const attachment of original?.attachments??[]) dialog.append(button('Open Original Attachment � '+attachment.name,safe(()=>inPreview(async preview=>{
        const file=await rpc('read_original_payment_document',{p_draft:record.id,p_id:attachment.id});
        if (!['application/pdf','image/png','image/jpeg'].includes(file.mime)) throw Error('Unsupported attachment type.');
        openPreview(file.mime,binary(atob(file.content)),preview);
      }))));
      dialog.append(button('Close',()=>dialog.close()));
      dialog.addEventListener('close',()=>dialog.remove(),{once:true});document.body.append(dialog);dialog.showModal();
    })),button('Open Payment Report PDF',safe(()=>inPreview(async preview=>{
      openPreview('application/pdf',reportPdf(record,await load()),preview);
    })))];
  }
  return {controls};
};

