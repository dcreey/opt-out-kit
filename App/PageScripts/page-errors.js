(function(){
  // The error messages a page shows anywhere, read after the person pressed its own button and nothing came of it: a form that refuses a box often says so
  // next to the box, far above the button the person is looking at (HubSpot, WPForms, Gravity Forms, Contact Form 7). Read, never scrolled to: the screen says
  // what the message is. At most three, each short. A cookie banner's text is never one.
  var shown=function(e){var r=e.getBoundingClientRect(); return r.width>0&&r.height>0;};
  var known='.hs-error-msg,.hs-error-msgs label,label.wpforms-error,.wpforms-error-container,.validation_message,.gfield_validation_message,.wpcf7-not-valid-tip,.wpcf7-response-output,.invalid-feedback,.field-error,.error-message,.errorMessage,.form-error,[role=alert],[aria-live=assertive]';
  var errorClass=/(^|[\s_-])(error|errors|invalid|validation)([\s_-]|$)/i;
  var banner=/cookie|consent|onetrust|cmp|gdpr/i;
  var out=[], seen={};
  var add=function(e){
    if(!e||!shown(e)||e.querySelector('input,select,textarea,form')) return;
    for(var p=e;p&&p.nodeType===1;p=p.parentElement){if(banner.test((p.id||'')+' '+(typeof p.className==='string'?p.className:''))) return;}
    var t=(e.innerText||'').replace(/\s+/g,' ').trim();
    if(t.length<3||t.length>200||seen[t]) return;
    seen[t]=true; out.push(t);};
  document.querySelectorAll(known).forEach(add);
  // A box marked invalid: the message it points to, or the error-looking text beside it.
  document.querySelectorAll('[aria-invalid=true]').forEach(function(b){
    var ids=(b.getAttribute('aria-describedby')||'').split(/\s+/).filter(Boolean);
    ids.forEach(function(id){add(document.getElementById(id));});});
  // Any other element whose class or id says error, with text of its own (not a whole section).
  document.querySelectorAll('[class*=rror],[class*=nvalid],[id*=rror]').forEach(function(e){
    var name=(typeof e.className==='string'?e.className:'')+' '+(e.id||'');
    if(errorClass.test(name.replace(/([a-z])([A-Z])/g,'$1 $2'))) add(e);});
  return JSON.stringify(out.slice(0,3));})();
