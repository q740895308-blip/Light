const assert = require('node:assert/strict');

async function verifyAspectMotion(page) {
    const run = () => page.evaluate(async () => {
        const frame = () => new Promise(resolve => requestAnimationFrame(resolve));
        const box = () => {
            const r = stage.getBoundingClientRect();
            return [r.x, r.y, r.width, r.height];
        };
        const near = (actual, expected, context) => {
            if (actual.some((value, i) => Math.abs(value - expected[i]) > .7))
                throw Error(context + ': ' + actual + ' vs ' + expected);
        };
        chooseBottom('宽高比', true);
        const pick = ratio => [...selector.querySelectorAll('button')].find(b => b.textContent === ratio).click();
        const transitions = ['16:9','1:1','4:3','1:1','16:9','4:3'];
        const lastTarget = () => {
            const {x,y,w,h} = posts.filter(m => m.type === 'frame').at(-1);
            return [x,y,w,h];
        };
        const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
        for (const ratio of transitions) {
            const start = box(), before = posts.length;
            pick(ratio);
            const target = lastTarget();
            const command = posts.slice(before).filter(m => m.type === 'frame');
            if (command.length !== 1 || command[0].animated === reduce) throw Error('draw command ' + ratio);
            const motion = stage.getAnimations()[0];
            if (reduce) {
                if (motion) throw Error('unexpected motion with Reduce Motion');
            } else {
                if (!motion || motion.effect.getTiming().duration !== 460) throw Error('missing aspect motion ' + ratio);
                motion.pause();
                const span = target.map((v,i) => v - start[i]);
                const axis = span.reduce((index,v,i) => Math.abs(v) > Math.abs(span[index]) ? i : index,0);
                let prior = 0, halfway = 0;
                for (let i=0; i<=60; i++) {
                    motion.currentTime = 460*i/60;
                    const pos = box(), progress = (pos[axis] - start[axis])/span[axis];
                    if (progress < prior-.002 || progress < -.002 || progress > 1.002) throw Error('aspect reversed ' + ratio);
                    near(pos,start.map((value,j) => value + span[j]*progress),'edge timing ' + ratio);
                    if (i===30) halfway=progress;
                    prior=progress;
                }
                if (halfway < .70 || halfway > .99) throw Error('aspect easing ' + halfway);
                motion.finish();
            }
            await frame(); await frame();
            near(box(),target,'landed ' + ratio);
            // A geometry observation or camera state report after completion cannot restart the motion.
            window.receiveCamera({...window.nativeCameraState});
            await frame();
            near(box(),target,'late frame ' + ratio);
            if (posts.slice(before).filter(m => m.type === 'frame').length!==1) throw Error('duplicate destination ' + ratio);
        }
        if (!reduce) {
            const before = posts.length;
            for (const ratio of ['16:9','4:3','1:1','16:9','4:3']) {
                const previous = box();
                pick(ratio);
                const motion = stage.getAnimations()[0];
                motion.pause(); motion.currentTime=0;
                near(box(),previous,'retarget origin ' + ratio);
                motion.currentTime=95;
            }
            stage.getAnimations()[0].finish();
            await frame(); await frame();
            near(box(),lastTarget(),'retarget finish');
            if (posts.slice(before).filter(m=>m.type==='frame').length!==5) throw Error('unexpected retarget command');
        }
        leavePicker();
        return transitions.length;
    });
    assert.equal(await run(),6);
    await page.emulateMedia({reducedMotion:'reduce'});
    try { assert.equal(await run(),6) }
    finally { await page.emulateMedia({reducedMotion:'no-preference'}) }
    console.log('PASS six aspect changes, all edges sampled at 61 positions, interrupted retargets and reduced motion');
}
module.exports={verifyAspectMotion};
