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
    private static final int[] RIM = {0xffffd60a,0xffff9500,0xffff2d55,0xffaf52de,0xff5856d6};
    private final RadialGradient sky = new RadialGradient(0,0,150,
        new int[]{0xff080520,0xff382781,0x007526d3},new float[]{0,.55f,1},Shader.TileMode.CLAMP);
    private final LinearGradient planet = new LinearGradient(0,-10,0,10,
        new int[]{0xffff9500,0xffff2d55,0xffaf52de},null,Shader.TileMode.CLAMP);
    private final RadialGradient[] lights = {
        light(0x32d9ff), light(0x187aff), light(0xff408c), light(0xb856ff)
    };
    private final RadialGradient core = new RadialGradient(0,0,1,
        new int[]{0xf5ffffff,0x8032d9ff,0x0032d9ff},null,Shader.TileMode.CLAMP);

    private static RadialGradient light(int rgb) {
        return new RadialGradient(0,0,105,new int[]{0xdb000000|rgb,0x73000000|rgb,rgb},null,Shader.TileMode.CLAMP);
    }

    boolean aurora() { return "aurora".equals(style) && ValueAnimator.areAnimatorsEnabled(); }

    private String style = "vortex";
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
        if (active) {
            style = getContext().getSharedPreferences("earhop",0).getString("portalAnimation","orbit");
            phase = 0;
            invalidate();
        }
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
        if (!"vortex".equals(style)) {
            c.scale(getWidth()/116f, getHeight()/300f);
            if ("aurora".equals(style)) drawGlow(c);
            else drawRings(c);
            return;
        }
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

    private void drawGlow(Canvas c) {
        double angle = Math.toRadians(phase);
        c.scale(.72f,1);
        paint.setStyle(Paint.Style.FILL);
        paint.setAlpha(255);
        for (int i=0; i<lights.length; i++) {
            double a = angle + i*Math.PI/2;
            c.save();
            c.translate(12+16*(float)Math.cos(a),44*(float)Math.sin(a));
            paint.setShader(lights[i]);
            c.drawCircle(0,0,105,paint);
            c.restore();
        }
        float radius = 90+8*(float)Math.sin(angle);
        c.scale(radius,radius);
        paint.setShader(core);
        c.drawCircle(0,0,1,paint);
        paint.setShader(null);
    }

    private void drawRings(Canvas c) {
        float progress = phase / 360f;
        paint.setStyle(Paint.Style.STROKE);
        if ("ripple".equals(style)) {
            paint.setColor(0xff63e6dc);
            for (int i=0; i<4; i++) {
                float t = (progress+i*.25f)%1;
                float r = 36+108*t;
                paint.setStrokeWidth(4-3*t);
                paint.setAlpha((int)(255*Math.sin(Math.PI*t)));
                c.drawOval(-r*.56f,-r,r*.56f,r,paint);
            }
            return;
        }
        float drift = (float)Math.sin(Math.toRadians(phase));
        c.save();
        c.scale(.48f,1);
        paint.setStyle(Paint.Style.FILL);
        paint.setAlpha(255);
        paint.setShader(sky);
        c.drawCircle(0,0,150,paint);
        paint.setShader(null);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeWidth(11);
        for (int i=0; i<RIM.length; i++) {
            paint.setColor(RIM[i]);
            c.drawCircle(0,0,74+i*10+drift*3,paint);
        }
        c.restore();
        paint.setStrokeWidth(1.4f);
        paint.setColor(Color.WHITE);
        for (int i=0; i<14; i++) {
            float t = (progress+i*.618f)%1;
            float x = 42+65*t, y = i*73%240-120;
            paint.setAlpha((int)(255*Math.sin(Math.PI*t)));
            c.drawLine(x-2,y,x+2,y,paint);
            c.drawLine(x,y-3,x,y+3,paint);
        }
        c.translate(79+9*drift,-66+9*(float)Math.cos(Math.toRadians(phase)));
        c.rotate(-18);
        paint.setAlpha(255);
        paint.setStyle(Paint.Style.FILL);
        paint.setShader(planet);
        c.drawCircle(0,0,10,paint);
        paint.setShader(null);
        paint.setColor(RIM[0]);
        paint.setStrokeWidth(2);
        paint.setStyle(Paint.Style.STROKE);
        c.drawOval(-17,-4,17,4,paint);
    }
}
