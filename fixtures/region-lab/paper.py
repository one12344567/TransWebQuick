"""Build the selectable and raster versions of the same scientific page."""
from pathlib import Path
import subprocess
from shutil import copyfile
from reportlab.pdfgen.canvas import Canvas
from reportlab.lib.colors import HexColor
from reportlab.lib.utils import simpleSplit

lab = Path(__file__).resolve().parent
out = lab.parents[1] / "output/pdf"
out.mkdir(parents=True, exist_ok=True)
pdf = out / "operator.pdf"
c = Canvas(str(pdf), pagesize=(680, 784), invariant=True)
c.setTitle("Alignment with a frozen detector | Reading test")
ink, teal, gray = "#162936", "#076f68", "#49637a"
def text(x,y,string,font="Times-Roman",size=16,color=ink):
    assert x+c.stringWidth(string,font,size)<662,string
    c.setFillColor(HexColor(color))
    c.setFont(font,size)
    c.drawString(x,784-y,string)
def rect(x,y,w,h,color):
    c.setFillColor(HexColor(color))
    c.rect(x,784-y-h,w,h,fill=1,stroke=0)
def para(y,string):
    for i,line in enumerate(simpleSplit(string,"Times-Roman",16,594)):
        text(43,y+i*21,line)
def head(y,label):
    text(43,y,label,"Helvetica-Bold",15,teal)
text(42,34,"READING TEST     /     COMPUTER VISION","Helvetica-Bold",10,teal)
text(565,34,"CASE   01","Helvetica-Bold",10,teal)
rect(42,46,596,1,teal)
text(42,88,"Alignment with a frozen detector","Times-Bold",29)
para(121,"We compare two designs for processing asynchronous observations. The token-based design tracks points, while the grid-based design aligns a dense feature map. The choice of operator depends on the aforementioned detector architecture.")
rect(42,190,596,175,"#eaf3f3")
text(60,216,"A    /    Grid-based 3D object detector","Helvetica-Bold",13)
for x,label in [(75,"Input features"),(511,"Aligned features")]:
    for i in range(4):
        for j in range(3):
            rect(x+i*22,242+j*22,21,21,["#237b75","#9fcfcb","#d0e7de","#6db6b0"][(i+j*3+(x==511))%4])
    text(x-4,336,label,"Helvetica",12)
for x,w in [(167,94),(413,91)]:
    rect(x,273,w,2,teal)
    p=c.beginPath()
    p.moveTo(x+w,784-274)
    p.lineTo(x+w-9,784-269)
    p.lineTo(x+w-9,784-279)
    p.close()
    c.drawPath(p,fill=1,stroke=0)
rect(268,244,137,60,"#bad6f0")
text(289,279,"grid sample","Helvetica-Bold",16)
text(282,336,"grid_sample","Courier",15)
text(43,391,"Figure 1. The operator samples the input features at coordinates given by a reference grid.","Times-Italic",15,gray)
head(436,"Training objective")
para(466,"AsyncBEV can be trained by back-propagating through an existing frozen object detector framework, using the regular object detection losses.")
para(528,"The detector weights remain fixed. Gradients still pass through the detector to update the alignment module. Do not confuse a frozen parameter with a blocked gradient.")
head(606,"Control example")
para(636,"In the design handbook, each page shows a different grid sample. Here the phrase denotes an example of a page layout, without any operation on tensor coordinates.")
rect(42,719,596,1,teal)
text(42,745,"SELECTION    /    OPERATOR    /    CONTEXT","Helvetica-Bold",10,teal)
text(622,745,"01","Helvetica-Bold",10,teal)
c.showPage()
c.save()
copyfile(pdf,lab / pdf.name)
subprocess.run(["pdftoppm","-singlefile","-r","144","-png",str(pdf),str(lab/"operator")],check=True)
