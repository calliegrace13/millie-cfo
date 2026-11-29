// Import only an explicitly supplied export; no credentials or remote requests.
export function purchaseSources(text:string){
 if(text.length>1000000)throw Error('Choose an export under 1 MB.');
 const rows:string[][]=[];let row:string[]=[],cell='',quoted=false;
 for(let i=0;i<text.length;i++){
  const c=text[i];
  if(c==='"'){if(quoted&&text[i+1]==='"'){cell+='"';i++;}else if(quoted||cell==='')quoted=!quoted;else throw Error('Invalid CSV quoting.');}
  else if(c===','&&!quoted){row.push(cell);cell='';}
  else if((c==='\n'||c==='\r')&&!quoted){if(c==='\r'&&text[i+1]==='\n')i++;row.push(cell);if(row.some(x=>x.trim()))rows.push(row);row=[];cell='';}
  else cell+=c;
 }
 if(quoted)throw Error('The export has an unclosed quoted field.');
 row.push(cell);if(row.some(x=>x.trim()))rows.push(row);
 const header=rows.shift()?.map(x=>x.replace(/^\uFEFF/,'').trim().toLowerCase())||[];
 const keys=['order_id','date','currency','total','items'];
 if(keys.some(k=>!header.includes(k))||new Set(header).size!==header.length)throw Error('Use the template columns: order_id,date,currency,total,items. One row per order or charged shipment.');
 if(!rows.length||rows.length>10)throw Error('Import one to ten orders per review batch.');
 const seen=new Set<string>();
 return rows.map((r,i)=>{
  const get=(k:string)=>String(r[header.indexOf(k)]||'').trim();
  const id=get('order_id'),date=get('date'),currency=get('currency'),total=get('total'),items=get('items');
  if(r.length!==header.length||!id||id.length>100||!/^\d{4}-\d{2}-\d{2}$/.test(date)||!Number.isFinite(Date.parse(date))||new Date(date).toISOString().slice(0,10)!==date||!/^[A-Z]{3}$/.test(currency)||!/^\d{1,8}(\.\d{1,2})?$/.test(total)||Number(total)<=0||!items||items.length>15000)throw Error('Check order row '+(i+2)+': use an ISO date, three-letter currency, positive order total and item details.');
  if(seen.has(id))throw Error('Duplicate order reference. Use a separate shipment reference for split charges.');seen.add(id);
  return {name:'Amazon import · '+id,text:'User-supplied Amazon order export; unverified supporting evidence.\nOrder reference: '+id+'\nOrder date: '+date+'\nOrder/charged shipment total: '+currency+' '+total+'\nItems: '+items+'\nSource row: '+(i+2)+'\nCompare payment date, card, refunds and split shipments with the bank record before confirming. Order totals are not proof of a bank charge.'};
 });
}
