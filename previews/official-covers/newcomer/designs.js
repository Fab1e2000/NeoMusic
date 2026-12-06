// All coordinates below are in a 248 × 330 card. Text is composed by the page.
const coverDesigns = (() => {
  const tau = Math.PI * 2;
  const clamp = x => Math.max(0, Math.min(1, x));
  const mix = (a, b, t) => a + (b - a) * t;
  function ease(start, end, t) {
    const p = clamp((t - start) / (end - start));
    return p * p * (3 - 2 * p);
  }
  function paper(ctx, color, stroke) {
    ctx.fillStyle = color;
    ctx.fillRect(0, 0, 248, 330);
    ctx.lineWidth = 3.1;
    ctx.strokeStyle = stroke;
  }
  function focus(ctx, t) {
    paper(ctx, '#ff7300', '#ffd0a2');
    // Constant spacing and radial speed; only the outermost ring fades in.
    const step = 32.25;
    let radius = (31.1 - t * step / 2.72 + step) % step;
    for (; radius < 122; radius += step) {
      ctx.globalAlpha = (1 - ease(97, 122, radius)) * ease(0, 4, radius);
      ctx.beginPath();
      ctx.arc(124, 133, radius, 0, tau);
      ctx.stroke();
    }
    ctx.globalAlpha = 1;
  }

  function happy(ctx, t) {
    paper(ctx, '#fca000', '#ffe398');
    // A small anticipation and recovery, a hold, then an accelerating half-turn.
    const distance = Math.abs(t - .28);
    const radius = 91 + 15 * ease(0, .95, Math.min(distance, 4 - distance));
    const spin = [[0,0],[1.83,0],[2,2.3],[2.17,12],[2.33,36],[2.5,81],[2.67,123],[2.83,148],[3,163],[3.25,175],[3.6,180],[4,180]];
    const angle = curve(spin, t);
    ctx.translate(124,135);
    ctx.rotate(angle * Math.PI / 180);
    ctx.beginPath();
    ctx.moveTo(0,-radius);
    for (let i=0;i<4;i++) {
      ctx.quadraticCurveTo(radius*.25, -radius*.25, radius, 0);
      ctx.rotate(Math.PI/2);
    }
    ctx.closePath();
    ctx.stroke();
  }

  function curve(keys, t) {
    const j = keys.findIndex(([time]) => time >= t);
    if (j < 1) return keys[j === 0 ? 0 : keys.length-1][1];
    const [x,a] = keys[j-1], [y,b] = keys[j];
    const p = (t-x)/(y-x);
    const prev = keys[Math.max(0,j-2)], next = keys[Math.min(keys.length-1,j+1)];
    const m = prev[1]===a ? 0 : (b-prev[1])/(y-prev[0])*(y-x);
    const n = next[1]===b ? 0 : (next[1]-a)/(next[0]-x)*(y-x);
    return mix(a,b,p*p*(3-2*p)) + p*(1-p)*((1-p)*m-p*n);
  }

  // Each oval rocks about its contact point. The lower oval leads the upper two.
  const stones = [
    [187,98,42,[-.10,5.12,.16,2.54,.22,-.86,-.27,-.37,-.14]],
    [111,81,35,[-.19,4.80,-1.97,1.91,-1.77,-.69,.54,-.27,.26]],
    [54,52,22,[-.27,3.78,-3.85,.08,-2.77,.16,.73,.19,.20]]
  ];
  function leisure(ctx,t) {
    paper(ctx,'#1ea7ff','#7edefe');
    for (const [y,rx,ry,coeff] of stones) {
      let degrees = coeff[0];
      for (let k=1;k<=4;k++) {
        const phase = tau*k*t/8.7;
        degrees += coeff[2*k-1]*Math.sin(phase) + coeff[2*k]*Math.cos(phase);
      }
      const angle = degrees*Math.PI/180;
      ctx.beginPath();
      ctx.ellipse(124+ry*Math.sin(angle),y,rx,ry,angle,0,tau);
      ctx.stroke();
    }
  }

  const fanPalettes = [
    [['#399d89','#2c69b2'],['#219779','#2862ae'],['#2e1979','#2b4ca4'],['#2b51aa','#2e267e'],['#502695','#30136c']],
    [['#55269a','#2b1267'],['#421698','#2955b4'],['#301980','#2a58b0'],['#1f977c','#2864aa'],['#399b85','#2d6cad']]
  ];
  function fan(ctx,t) {
    const half = 5.53, s=t%half, side=Math.floor(t/half)%2;
    const angles=[45,55,69.5,82,90];
    function paint(layer, angle, palette, outside=false) {
      if (angle<=0 && !outside || angle>=90 && outside) return;
      const colors=fanPalettes[palette][layer];
      const g=ctx.createLinearGradient(0,0,248,0);
      for(let j=0;j<=12;j++) {
        const weight=.5-.48*Math.cos(j/12*tau*1.1 - tau*(t/2.765) + layer*.87);
        const rgb=colors.map(c=>[1,3,5].map(i=>parseInt(c.slice(i,i+2),16)));
        g.addColorStop(j/12,'rgb('+rgb[0].map((v,i)=>Math.round(mix(v,rgb[1][i],weight))).join(',')+')');
      }
      ctx.fillStyle=g;
      const slope=Math.tan(Math.min(angle,89.999)*Math.PI/180);
      const edge=165*slope;
      ctx.beginPath();
      if (outside) ctx.rect(0,0,248,330);
      ctx.moveTo(248,165);ctx.lineTo(0,165-edge);ctx.lineTo(0,165+edge);ctx.closePath();ctx.fill('evenodd');
    }
    // Previous outer color gives way to the opposite center as the fan folds shut.
    ctx.fillStyle = fanPalettes[1-side][0][0];
    ctx.fillRect(0,0,248,330);
    paint(0,90,1-side);
    for(let i=4;i>=0;i--){
      const fold=ease(2.26+i*.09,3.04+i*.11,s);
      const close=ease(3.26,3.78,s);
      paint(i,mix(angles[i],45,fold)*(1-close),side);
    }
    for(let i=1;i<5;i++) {
      const settle=ease(3.37+i*.10,4.99+i*.07,s);
      paint(i,mix(90,angles[i-1],settle),1-side,true);
    }
  }

  // Soft folds are continuous Gaussian color ribbons, parameterized by four
  // centerline knots, two end widths, longitudinal center, length and intensity.
  const surface=document.createElement('canvas');
  const field=surface.getContext('2d');
  surface.width=144;surface.height=192;
  const pixels=field.createImageData(surface.width,surface.height);
  const bell=Float32Array.from({length:4097},(_,i)=>Math.exp(-i/256));
  function gaussian(x) { return bell[Math.min(4096,Math.floor(128*x*x))]; }
  const channels=hex=>[1,3,5].map(i=>parseInt(hex.slice(i,i+2),16));
  function centerline(knots,u) {
    const [a,b,c,d]=knots;
    const k=6*(a-2*b+c),l=6*(b-2*c+d);
    const second=[0,(4*k-l)/15,(4*l-k)/15,0];
    const j=Math.min(2,Math.floor(u*3)),v=u*3-j,w=1-v;
    return w*knots[j]+v*knots[j+1]+((w*w*w-w)*second[j]+(v*v*v-v)*second[j+1])/6;
  }
  function ribbons(ctx,t,model) {
    const {times,poses,period,vertical}=model;
    let j=times.findIndex(x=>x>t)-1;
    if(j<0)j=times.length-1;
    const next=(j+1)%times.length;
    const interval=(times[next] || period)-times[j];
    const p=(t-times[j])/interval;
    const prev=(j+times.length-1)%times.length, after=(next+1)%times.length;
    const dt0=(times[next]-times[prev]+period)%period, dt1=(times[after]-times[j]+period)%period;
    const strokes=poses[j].map((params,i)=>params.map((v,k)=>{
      const w=poses[next][i][k];
      const m=(w-poses[prev][i][k])*interval/dt0, n=(poses[after][i][k]-v)*interval/dt1;
      return mix(v,w,p*p*(3-2*p))+p*(1-p)*((1-p)*m-p*n);
    }));
    // Build one soft-edge profile per brush; its two sides can have different widths.
    const profiles = strokes.map(q => {
      const power = 2 * Math.exp(q[10]);
      return Float32Array.from({length: 1025}, (_, j) =>
        Math.exp(-0.5 * Math.pow(j / 128, power)));
    });
    const width=surface.width,height=surface.height;
    const rows=vertical?height:width,cols=vertical?width:height;
    for(let row=0;row<rows;row++) {
      const u=row/(rows-1);
      const brushes=strokes.map(q=>[centerline(q,u),Math.exp(-mix(q[4],q[5],u)),clamp(q[8])*gaussian((u-q[6])*Math.exp(-q[7])), Math.exp(q[9]), Math.exp(-q[9])]);
      for(let col=0;col<cols;col++) {
        const v=col/(cols-1);
        let [r,g,b]=model.paper;
        for(let i=0;i<brushes.length;i++) {
          const brush=brushes[i],c=model.inks[i];
          const distance=(v-brush[0])*brush[1];
          const offset=Math.abs(distance)*(distance<0 ? brush[3] : brush[4]);
          const alpha=brush[2]*profiles[i][Math.min(1024, Math.round(128*offset))];
          r+=alpha*(c[0]-r);g+=alpha*(c[1]-g);b+=alpha*(c[2]-b);
        }
        const k=(vertical?row*width+col:col*width+row)*4;
        pixels.data[k]=r;pixels.data[k+1]=g;pixels.data[k+2]=b;pixels.data[k+3]=255;
      }
    }
    field.putImageData(pixels,0,0);
    ctx.drawImage(surface,0,0,248,330);
  }
  const designs={focus:{period:2.72,draw:focus},happy:{period:4,draw:happy},leisure:{period:8.7,draw:leisure},discovery:{period:11.06,draw:fan}};
  for(const [id,model] of Object.entries(ribbonDesigns)) {
    model.inks=model.colors.map(channels);model.paper=channels(model.base);
    designs[id]={period:model.period,draw:(ctx,t)=>ribbons(ctx,t,model)};
  }
  return designs;
})();
