package com.earhop.logger;

import android.animation.ValueAnimator;
import android.content.Context;
import android.graphics.*;
import android.view.View;

final class PortalView extends View {
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RadialGradient halo = new RadialGradient(0, 0, 1,
        new int[]{0xff060723,0xff151052,0xffad5bff,0xff60edff,0x99426dff,0x001b55ff},
        new float[]{0,.27f,.39f,.45f,.58f,1}, Shader.TileMode.CLAMP);
    private final ValueAnimator cycle = ValueAnimator.ofFloat(0, 360);
    private float phase, targetY;

    PortalView(Context context) {
        super(context);
        cycle.setDuration(2250);
        cycle.setRepeatCount(ValueAnimator.INFINITE);
        cycle.setInterpolator(null);
        cycle.addUpdateListener(a -> {
            phase = (float)a.getAnimatedValue();
            setY(getY() + (targetY-getY())*.32f);
            invalidate();
        });
    }

    void follow(float y) {
        targetY = y;
        if (!cycle.isStarted()) setY(y);
    }

    void pulse(boolean active) {
        targetY = getY();
        if (!active) cycle.cancel();
        else if (ValueAnimator.areAnimatorsEnabled() && !cycle.isStarted()) cycle.start();
    }

    @Override protected void onDetachedFromWindow() {
        pulse(false);
        super.onDetachedFromWindow();
    }

    @Override protected void onDraw(Canvas c) {
        c.translate(getWidth()*.06f, getHeight()*.5f);
        c.scale(getWidth()*.94f, getHeight()*.5f);
        paint.setAlpha(255);
        paint.setStyle(Paint.Style.FILL);
        paint.setShader(halo);
        c.drawCircle(0,0,1,paint);
        paint.setShader(null);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeCap(Paint.Cap.ROUND);
        for (int i=0; i<22; i++) {
            float r = .17f + .022f*i;
            float angle = phase*(i%2==0 ? 1 : -1) + i*137.5f;
            paint.setStrokeWidth(i%3==0 ? .012f : .006f);
            paint.setColor(i%3==0 ? 0xfff1ffff : i%3==1 ? 0xcc89edff : 0xccce99ff);
            c.drawArc(-r,-r,r,r,angle,35+i%5*13,false,paint);
        }
        paint.setStrokeWidth(.014f);
        paint.setColor(0xffd9ffff);
        c.drawCircle(0,0,.45f,paint);
        paint.setStyle(Paint.Style.FILL);
        for (int i=0; i<40; i++) {
            double angle = Math.toRadians(i*137.5 + phase);
            float t = ((i*41 + 360 - phase)%180)/180;
            float r = .43f + t*.54f;
            paint.setAlpha((int)(255 * Math.sin(Math.PI*t)));
            c.drawCircle((float)Math.cos(angle)*r,(float)Math.sin(angle)*r,i%4==0 ? .016f : .008f,paint);
        }
    }
}
